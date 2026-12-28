// Stage 2: Zeno's contextual visual escrow guidance in the conversation UI.
//
// Verifies against real widgets and the real HTTP transport fake:
//  - exact R2 media.broka.co.ke URLs render inside Zeno's chat (decoded image
//    widgets, not placeholders), with aspect ratio, loading/error fallback
//    and Retry, and never more than the relevant image per reply;
//  - product vs service illustrations map correctly and switch cleanly;
//  - follow-ups keep context without repeating the same image unnecessarily;
//  - Continue/Back and the interactive screen-check controls send real turns;
//  - full-screen zoom viewer opens and closes;
//  - Stage 1 EscrowDealContext (counterparty, item, amount, role) reaches the
//    server intact and is never invented when missing;
//  - text and voice (TTS) guidance continue working; image failure never
//    breaks the chat; unsupported stages are not fabricated; zero financial
//    requests or external launches happen from guidance.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:broka/core/network/api_client.dart';
import 'package:broka/features/safe_payment/escrow_services_screen.dart';
import 'package:broka/features/safe_payment/preparation/deal_context.dart';
import 'package:broka/features/safe_payment/preparation/preparation_context_repository.dart';
import 'package:broka/features/safe_payment/safe_payment.dart';
import 'package:broka/features/zeno_assistant/domain/zeno_visual_guide.dart';
import 'package:broka/features/zeno_assistant/presentation/zeno_visual_card.dart';
import 'package:broka/features/zeno_assistant/zeno_voice_sound.dart';
import 'package:broka/models/listing.dart';
import 'package:broka/screens/negotiate_screen.dart';
import 'package:broka/screens/zeno_screen.dart';
import 'package:broka/services/api_service.dart';
import 'package:broka/services/zeno_chat_store.dart';
import 'package:broka/widgets/chat_parts.dart';

import 'support/fake_api.dart';
import 'support/fake_tts.dart';

const _urls = {
  'ke_homepage': 'https://media.broka.co.ke/img/escrow_guides/01-homepage-example.webp',
  'ke_product_details': 'https://media.broka.co.ke/img/escrow_guides/02-product-details-airtel-router.webp',
  'ke_service_details': 'https://media.broka.co.ke/img/escrow_guides/03-service-details-logo-design.webp',
  'ke_payment_details': 'https://media.broka.co.ke/img/escrow_guides/04-payment-details-masked-demo.webp',
};

Map<String, dynamic> _assetJson(String id, {String? urlOverride, List<String>? warnings}) {
  final meta = {
    'ke_homepage': ('provider_intro', 'all', 'Kenya Escrow homepage'),
    'ke_product_details': ('transaction_details', 'product', 'Transaction details — product example'),
    'ke_service_details': ('transaction_details', 'service', 'Transaction details — service example'),
    'ke_payment_details': ('payment_details', 'all', 'Payment information screen'),
  }[id]!;
  return {
    'id': id,
    'url': urlOverride ?? _urls[id],
    'title': meta.$3,
    'caption': 'Reference screenshot of ${meta.$3}',
    'purpose': meta.$3,
    'stage': meta.$1,
    'transaction_type': meta.$2,
    'width': 1000,
    'height': 1500,
    'look_for': ['Checkpoint one for $id', 'Checkpoint two for $id'],
    'next_action': 'Next action explanation for $id',
    'warnings': warnings ?? ['Warning for $id'],
  };
}

Map<String, dynamic> _turnJson({
  required String reply,
  required String stage,
  int stageIndex = 0,
  String? tx,
  String? assetId,
  bool? back,
  String? urlOverride,
  List<String>? warnings,
}) {
  final labels = stage == 'provider_intro'
      ? 'Introduction'
      : stage == 'transaction_details'
          ? 'Transaction details'
          : 'Payment information';
  return {
    'reply': 'Kenya Escrow guide · $labels\n\n$reply',
    'action': null,
    'source': 'model',
    'suggestions': ['Can I change the duration?', 'What happens next?'],
    'visual_guide': {
      'provider_id': 'kenya_escrow',
      'provider_name': 'Kenya Escrow',
      'website': 'https://kenyaescrow.com',
      'stage': stage,
      'stage_index': stageIndex,
      'stage_count': 3,
      'stage_label': labels,
      if (tx != null) 'transaction_type': tx,
      'controls': [
        if (back ?? stageIndex > 0) {'id': 'back', 'label': 'Back', 'message': 'Back'},
        if (stageIndex < 2) {'id': 'continue', 'label': 'Continue', 'message': 'Continue'},
        {'id': 'sees_screen', 'label': 'I can see this screen', 'message': 'I can see this screen'},
        {'id': 'different_screen', 'label': 'My screen looks different', 'message': 'My screen looks different'},
        {'id': 'stuck', 'label': "I'm stuck", 'message': "I'm stuck"},
      ],
      'asset': assetId == null ? null : _assetJson(assetId, urlOverride: urlOverride, warnings: warnings),
    },
  };
}

List<Map> _turnRequests() => [
      for (final r in fakeRequests)
        if (r.uri.path == '/zeno/assistant/turn') (r.json as Map),
    ];


void main() {
  late HttpOverrides baseOverrides;
  final imageCalls = <String>[];
  final failingImages = <String>{};
  Uint8List? pngBytes;

  setUpAll(() async {
    installFakeApi();
    baseOverrides = HttpOverrides.current!;
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    for (final name in ['xyz.luan/audioplayers', 'xyz.luan/audioplayers.global', 'com.llfbandit.record/messages']) {
      messenger.setMockMethodCallHandler(MethodChannel(name), (_) async => null);
    }
    messenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/url_launcher'),
      (call) async => true,
    );
    messenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (call) async => Directory.systemTemp.path,
    );
    // Real decodable PNG bytes so Image.network renders real frames.
    final recorder = ui.PictureRecorder();
    ui.Canvas(recorder).drawRect(const ui.Rect.fromLTWH(0, 0, 100, 150), ui.Paint()..color = const Color(0xFF203040));
    final img = await recorder.endRecording().toImage(100, 150);
    pngBytes = (await img.toByteData(format: ui.ImageByteFormat.png))!.buffer.asUint8List();
    HttpOverrides.global = _GuideImageOverrides(baseOverrides, () => pngBytes!, imageCalls, failingImages);
  });

  setUp(() async {
    imageCache.clear();
    imageCache.clearLiveImages();
    imageCalls.clear();
    failingImages.clear();
    SharedPreferences.setMockInitialValues({
      'auth_token': 'tok-buyer',
      'user_id': 'buyer-1',
      'user_name': 'Amina',
    });
    await ApiService.loadSavedSession();
    await apiClient.loadToken();
    ApiService.currentUserId = 'buyer-1';
    ApiService.currentUserName = 'Amina';
    clearFakeRequests();
    PreparationContextRepository.clearContactCache();
    SafePaymentRepository.clearCache();
    ZenoVoiceSound.debugReset();
    ZenoVoiceSound.on.value = false;
  });

  tearDown(() {
    setFakeRoute(null);
    // Keep our image-serving wrapper (it delegates non-image hosts to fake_api).
    HttpOverrides.global = _GuideImageOverrides(baseOverrides, () => pngBytes!, imageCalls, failingImages);
  });

  Future<void> pumpBounded(WidgetTester tester, [int count = 40]) async {
    for (var i = 0; i < count; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> pumpZeno(WidgetTester tester, ZenoScreen screen) async {
    tester.view.physicalSize = const Size(390 * 2, 844 * 2);
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      debugShowCheckedModeBanner: false,
      home: KeyedSubtree(key: UniqueKey(), child: screen),
    ));
    await pumpBounded(tester, 30);
  }

  Future<void> typeAndSend(WidgetTester tester, String text) async {
    final field = find.byType(TextField).last;
    await tester.ensureVisible(field);
    await tester.enterText(field, text);
    await pumpBounded(tester, 6);
    final btn = find.byType(ChatSendButton).last;
    await tester.tap(btn, warnIfMissed: false);
    await pumpBounded(tester, 45);
  }

  Future<void> tapControl(WidgetTester tester, String key) async {
    final f = find.byKey(ValueKey(key)).last;
    await tester.ensureVisible(f);
    await pumpBounded(tester, 5);
    await tester.tap(f, warnIfMissed: false);
    await pumpBounded(tester, 45);
  }

  testWidgets('1. Provider card Zeno guide me opens visual guide and renders homepage image in chat',
      (tester) async {
    setFakeRoute((uri) {
      if (uri.host == 'media.broka.co.ke') return null; // handled by image overrides
      if (uri.path == '/pricing/safe-payment') {
        return {
          'in_app_payments': false, 'message': '', 'advice': <String>[], 'disclaimer': 'Independent services',
          'providers': [
            {
              'id': 'kenyaescrow', 'name': 'Kenya Escrow', 'url': 'https://kenyaescrow.com',
              'canonical_domain': 'kenyaescrow.com', 'tagline': 'Escrow services', 'note': '',
              'fees': 'Fees', 'limits': 'Limits', 'review_label': 'Under review: not yet verified by Broka',
              'transaction_setup': {'counterparty_fields': {}},
            },
          ],
        };
      }
      if (uri.path == '/zeno/assistant/turn') {
        return _turnJson(reply: 'Here is how Kenya Escrow introduces itself.', stage: 'provider_intro', assetId: 'ke_homepage');
      }
      return null;
    });

    tester.view.physicalSize = const Size(390 * 2, 844 * 2);
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.reset);
    final info = SafePaymentInfo.fromJson({
      'in_app_payments': false, 'message': '', 'advice': <String>[], 'disclaimer': 'Independent services',
      'providers': [
        {
          'id': 'kenyaescrow', 'name': 'Kenya Escrow', 'url': 'https://kenyaescrow.com',
          'canonical_domain': 'kenyaescrow.com', 'tagline': 'Escrow services', 'note': '',
          'fees': 'Fees', 'limits': 'Limits', 'review_label': 'Under review: not yet verified by Broka',
          'transaction_setup': {'counterparty_fields': {}},
        },
      ],
    });
    await tester.pumpWidget(MaterialApp(home: EscrowServicesScreen(repository: _FixedSafePaymentRepo(info))));
    await pumpBounded(tester, 20);
    final zenoBtn = find.byKey(const ValueKey('zeno-kenyaescrow'));
    await tester.scrollUntilVisible(zenoBtn, 250, scrollable: find.byType(Scrollable).first, maxScrolls: 60);
    await pumpBounded(tester, 5);
    await tester.tap(zenoBtn);
    await pumpBounded(tester, 45);

    expect(find.byType(ZenoScreen), findsOneWidget);
    expect(find.byType(ZenoVisualCard), findsOneWidget);
    final req = _turnRequests().single['guide_context'] as Map;
    expect(req['provider_id'], 'kenya_escrow');
    expect(req['visual_guide'], isTrue);
    // Image actually rendered as decoded widget from exact R2 URL, not all four images.
    expect(imageCalls, contains(_urls['ke_homepage']));
    expect(imageCalls.where((u) => _urls.values.contains(u)).toSet(), {_urls['ke_homepage']});
    expect(find.text('Checkpoint one for ke_homepage'), findsOneWidget);
    expect(find.textContaining('Next action explanation for ke_homepage'), findsOneWidget);
    expect(find.byKey(const ValueKey('vg-continue')), findsOneWidget);
    expect(find.byKey(const ValueKey('vg-sees_screen')), findsOneWidget);
    expect(find.byKey(const ValueKey('vg-different_screen')), findsOneWidget);
    expect(find.byKey(const ValueKey('vg-stuck')), findsOneWidget);
    expect(find.byKey(const ValueKey('vg-back')), findsNothing);
  });

  testWidgets('2. Product, service and payment illustrations render in Zeno with alternative stage rule',
      (tester) async {
    // Route by a script queue (deterministic order of sends).
    final replies = [
      _turnJson(reply: 'For your Airtel router, include Wi-Fi and power adapter in Description.',
          stage: 'transaction_details', stageIndex: 1, tx: 'product', assetId: 'ke_product_details'),
      _turnJson(reply: 'Duration is configurable; 7 days is just an example.',
          stage: 'transaction_details', stageIndex: 1, tx: 'product', assetId: null),
      _turnJson(reply: 'For a service like logo design, specify deliverables, formats and revisions.',
          stage: 'transaction_details', stageIndex: 1, tx: 'service', assetId: 'ke_service_details'),
      _turnJson(reply: 'Seller receives KSh 2,500 and buyer pays KSh 2,681 in this demo illustration.',
          stage: 'payment_details', stageIndex: 2, assetId: 'ke_payment_details'),
    ];
    setFakeRoute((uri) {
      if (uri.path == '/zeno/assistant/turn') {
        return replies.removeAt(0);
      }
      return null;
    });

    await pumpZeno(tester, const ZenoScreen(
      initialQuery: "I'm buying an Airtel router. What should I enter?",
      animateBackground: false,
      visualGuide: ZenoEscrowGuideConfig(providerId: 'kenya_escrow'),
    ));
    await pumpBounded(tester, 25);
    expect(find.byType(ZenoVisualCard), findsOneWidget);
    expect(find.text('Checkpoint one for ke_product_details'), findsOneWidget);
    expect(find.textContaining('For your Airtel router'), findsOneWidget);

    // Follow-up: backend dedups image (asset null) -> compact card without new image, context preserved.
    await typeAndSend(tester, 'Can I change the duration?');
    expect(find.textContaining('reference image not repeated'), findsOneWidget);
    final secondBody = _turnRequests()[1]['guide_context'] as Map;
    expect(secondBody['stage'], 'transaction_details');
    expect(secondBody['transaction_type'], 'product');
    expect((secondBody['shown_asset_ids'] as List).last, 'ke_product_details');

    // Switch product -> service: service illustration replaces for new answer, never consecutive mandatory steps.
    await typeAndSend(tester, "I'm paying someone to design a logo");
    expect(find.text('Checkpoint one for ke_service_details'), findsOneWidget);
    // Context attached to turn 3 was sent before turn 3's reply arrived (still product).
    expect(_turnRequests()[2]['guide_context']['transaction_type'], 'product');

    // Payment question shows payment example (and zero payment endpoints called).
    await typeAndSend(tester, 'Why is the buyer paying more than the seller receives?');
    expect(find.text('Checkpoint one for ke_payment_details'), findsOneWidget);
    // Server's turn 3 answer switched context to service; turn 4 carries it forward.
    expect(_turnRequests()[3]['guide_context']['transaction_type'], 'service');
    expect(find.textContaining('KSh 2,681'), findsWidgets);
    expect(fakeRequests.where((r) => r.uri.path.contains('/mpesa') || r.uri.path.contains('/deal/pay')), isEmpty);
    expect(fakeRequests.where((r) => r.method == 'POST' && r.uri.host == 'media.broka.co.ke'), isEmpty);
  });

  testWidgets('3. Continue and Back controls move stages and preserve context and tx type', (tester) async {
    final replies = [
      _turnJson(reply: 'Intro', stage: 'provider_intro', stageIndex: 0, assetId: 'ke_homepage'),
      _turnJson(reply: 'Service details', stage: 'transaction_details', stageIndex: 1, tx: 'service', assetId: 'ke_service_details'),
      _turnJson(reply: 'Payment info', stage: 'payment_details', stageIndex: 2, tx: 'service', assetId: 'ke_payment_details'),
      _turnJson(reply: 'Back to service details', stage: 'transaction_details', stageIndex: 1, tx: 'service', assetId: 'ke_service_details'),
    ];
    setFakeRoute((uri) {
      if (uri.path == '/zeno/assistant/turn') return replies.removeAt(0);
      return null;
    });
    await pumpZeno(tester, const ZenoScreen(
      initialQuery: 'Guide me through Kenya Escrow',
      animateBackground: false,
      visualGuide: ZenoEscrowGuideConfig(providerId: 'kenya_escrow', initialStage: 'provider_intro', initialTransactionType: 'service'),
    ));
    await pumpBounded(tester, 10);
    await tapControl(tester, 'vg-continue');
    expect(find.text('Checkpoint one for ke_service_details'), findsOneWidget);
    await tapControl(tester, 'vg-continue');
    expect(find.text('Checkpoint one for ke_payment_details'), findsOneWidget);
    await tapControl(tester, 'vg-back');
    expect(_turnRequests()[3]['message'], 'Back');
    expect((_turnRequests()[3]['guide_context'] as Map)['transaction_type'], 'service');
    expect(find.text('Checkpoint one for ke_service_details'), findsOneWidget);
    // Never showed both product and service examples.
    expect(imageCalls.where((u) => u == _urls['ke_product_details']), isEmpty);
  });

  testWidgets('4. Interactive choices I can see / looks different / stuck send conversational turns',
      (tester) async {
    final replies = [
      _turnJson(reply: 'Intro', stage: 'provider_intro', stageIndex: 0, assetId: 'ke_homepage'),
      _turnJson(reply: 'Great, check these points.', stage: 'provider_intro', stageIndex: 0, assetId: null),
      _turnJson(reply: 'Provider may have updated its layout; compare field labels.', stage: 'provider_intro', stageIndex: 0, assetId: null),
      _turnJson(reply: 'Detailed step by step help for homepage.', stage: 'provider_intro', stageIndex: 0, assetId: 'ke_homepage'),
    ];
    setFakeRoute((uri) {
      if (uri.path == '/zeno/assistant/turn') return replies.removeAt(0);
      return null;
    });
    await pumpZeno(tester, const ZenoScreen(
      initialQuery: 'What exactly is Kenya Escrow?',
      animateBackground: false,
      visualGuide: ZenoEscrowGuideConfig(providerId: 'kenya_escrow'),
    ));
    await pumpBounded(tester, 10);
    await tapControl(tester, 'vg-sees_screen');
    expect(_turnRequests()[1]['message'], 'I can see this screen');
    // Sees screen did not auto-advance to stage 2.
    expect((_turnRequests().last['guide_context'] as Map)['stage'], 'provider_intro');
    await tapControl(tester, 'vg-different_screen');
    expect(_turnRequests()[2]['message'], 'My screen looks different');
    await tapControl(tester, 'vg-stuck');
    expect(_turnRequests()[3]['message'], "I'm stuck");
  });

  testWidgets('5. Image load failure shows fallback without breaking chat and Retry reloads',
      (tester) async {
    failingImages.add(_urls['ke_product_details']!);
    final replies = [
      _turnJson(reply: 'Product explanation', stage: 'transaction_details', stageIndex: 1, tx: 'product', assetId: 'ke_product_details'),
      _turnJson(reply: 'Follow-up answer after image failure.', stage: 'transaction_details', stageIndex: 1, tx: 'product', assetId: null),
    ];
    setFakeRoute((uri) {
      if (uri.path == '/zeno/assistant/turn') return replies.removeAt(0);
      return null;
    });
    await pumpZeno(tester, const ZenoScreen(
      initialQuery: 'Show product example',
      animateBackground: false,
      visualGuide: ZenoEscrowGuideConfig(providerId: 'kenya_escrow'),
    ));
    await pumpBounded(tester, 20);
    expect(find.textContaining("Reference image couldn't load"), findsOneWidget);

    // Retry while still failing re-requests the image and keeps fallback.
    final retryBtn = find.byKey(const Key('visual-card-image-retry')).last;
    await tester.ensureVisible(retryBtn);
    await pumpBounded(tester, 5);
    final beforeRetry = imageCalls.length;
    await tester.tap(retryBtn);
    await pumpBounded(tester, 20);
    expect(imageCalls.length, greaterThan(beforeRetry));
    expect(find.textContaining("Reference image couldn't load"), findsOneWidget);

    // Clear failure and tap Retry again -> image loads and fallback disappears.
    failingImages.clear();
    imageCache.clear();
    imageCache.clearLiveImages();
    final retryBtn2 = find.byKey(const Key('visual-card-image-retry')).last;
    await tester.ensureVisible(retryBtn2);
    await pumpBounded(tester, 5);
    await tester.tap(retryBtn2);
    await pumpBounded(tester, 25);
    expect(find.textContaining("Reference image couldn't load"), findsNothing);
    expect(imageCalls, contains(_urls['ke_product_details']));

    // Conversation still works after image failure and recovery.
    await typeAndSend(tester, 'What about duration?');
    expect(find.textContaining('Follow-up answer after image failure.'), findsOneWidget);
  });

  testWidgets('6. Full-screen viewer opens with InteractiveViewer and closes cleanly', (tester) async {
    setFakeRoute((uri) => uri.path == '/zeno/assistant/turn'
        ? _turnJson(reply: 'Homepage', stage: 'provider_intro', assetId: 'ke_homepage')
        : null);
    await pumpZeno(tester, const ZenoScreen(
      initialQuery: 'What exactly is Kenya Escrow?',
      animateBackground: false,
      visualGuide: ZenoEscrowGuideConfig(providerId: 'kenya_escrow'),
    ));
    await pumpBounded(tester, 10);
    final tapImage = find.byKey(const Key('visual-card-image-tap'));
    await tester.ensureVisible(tapImage);
    await pumpBounded(tester, 5);
    await tester.tap(tapImage);
    await pumpBounded(tester, 15);
    expect(find.byKey(const Key('visual-image-viewer')), findsOneWidget);
    expect(find.byKey(const Key('visual-viewer-zoom')), findsOneWidget);
    expect(find.byType(InteractiveViewer), findsOneWidget);
    await tester.tap(find.byKey(const Key('visual-viewer-close')));
    await pumpBounded(tester, 15);
    expect(find.byKey(const Key('visual-image-viewer')), findsNothing);
    expect(find.byType(ZenoScreen), findsOneWidget);
  });

  testWidgets('7. Guide deal context sends only non-sensitive hints (privacy-aligned with web), never counterparty identifiers',
      (tester) async {
    const deal = EscrowDealContext(
      dealId: 'deal-99',
      listingId: 'listing-7',
      counterpartyId: 'seller-1',
      counterpartyName: 'Arnold',
      counterpartyPhone: '0712345678',
      itemDescription: 'Airtel 4G router',
      agreedAmount: 4800,
      currency: 'KES',
      role: 'buyer',
      roleKnownFromRecord: true,
      isExisting: true,
    );
    setFakeRoute((uri) => uri.path == '/zeno/assistant/turn'
        ? _turnJson(reply: 'Tailored to your router deal.', stage: 'transaction_details', stageIndex: 1, tx: 'product', assetId: 'ke_product_details')
        : null);
    await pumpZeno(tester, const ZenoScreen(
      initialQuery: 'Walk me through Kenya Escrow',
      animateBackground: false,
      visualGuide: ZenoEscrowGuideConfig(providerId: 'kenya_escrow', dealContext: deal),
    ));
    await typeAndSend(tester, 'What should I write in the description?');
    for (final body in _turnRequests()) {
      final ctx = body['guide_context'] as Map;
      final sentDeal = ctx['deal'] as Map;
      expect(sentDeal.keys.toSet(), {'item_description', 'agreed_amount', 'currency', 'role'});
      expect(sentDeal['item_description'], 'Airtel 4G router');
      expect(sentDeal['agreed_amount'], 4800);
      expect(sentDeal['currency'], 'KES');
      expect(sentDeal['role'], 'buyer');
      final encoded = body.toString();
      expect(encoded.contains('Arnold'), isFalse);
      expect(encoded.contains('0712345678'), isFalse);
      expect(encoded.contains('deal-99'), isFalse);
      expect(encoded.contains('listing-7'), isFalse);
      expect(encoded.contains('seller-1'), isFalse);
    }

    // Counterparty-only or empty deals omit the deal object rather than sending
    // names; phone/email typed into item text are stripped before sending.
    setFakeRoute((uri) => uri.path == '/zeno/assistant/turn'
        ? _turnJson(reply: 'Generic help.', stage: 'provider_intro', assetId: 'ke_homepage')
        : null);
    clearFakeRequests();
    await ZenoChatStore.clear('escrow_guide_kenya_escrow');
    await pumpZeno(tester, const ZenoScreen(
      initialQuery: 'What is Kenya Escrow?',
      animateBackground: false,
      visualGuide: ZenoEscrowGuideConfig(
        providerId: 'kenya_escrow',
        dealContext: EscrowDealContext(
          counterpartyName: 'Brian',
          itemDescription: 'Phone from brian@example.com or 0722 333 444',
          currency: 'KES',
        ),
      ),
    ));
    final firstDeal = _turnRequests().first['guide_context']['deal'] as Map;
    expect(firstDeal.containsKey('counterparty_name'), isFalse);
    expect(firstDeal.containsKey('agreed_amount'), isFalse);
    expect(firstDeal.containsKey('role'), isFalse);
    final sentItem = firstDeal['item_description'] as String;
    expect(sentItem, contains('Phone from'));
    expect(sentItem.contains('brian@example.com'), isFalse);
    expect(sentItem.contains('0722'), isFalse);
  });

  testWidgets('8. Voice / TTS speaks the explanation cleanly while image card renders', (tester) async {
    final tts = HandPlayedTts();
    final replies = [
      _turnJson(reply: 'First homepage answer.',
          stage: 'provider_intro', assetId: 'ke_homepage'),
      _turnJson(reply: 'Kenya Escrow holds M-Pesa payment until conditions are met, according to its homepage.',
          stage: 'provider_intro', assetId: null),
    ];
    setFakeRoute((uri) => uri.path == '/zeno/assistant/turn' ? replies.removeAt(0) : null);
    await pumpZeno(tester, ZenoScreen(
      initialQuery: 'What exactly is Kenya Escrow?',
      animateBackground: false,
      tts: tts,
      visualGuide: const ZenoEscrowGuideConfig(providerId: 'kenya_escrow'),
    ));
    final vol = find.byIcon(Icons.volume_off_rounded);
    expect(vol, findsOneWidget);
    await tester.tap(vol);
    await pumpBounded(tester, 5);
    await typeAndSend(tester, 'Tell me more about it');
    expect(tts.said.join(' '), contains('Kenya Escrow holds M-Pesa'));
    expect(tts.said.join(' '), isNot(contains('Kenya Escrow guide ·')));
    expect(find.byType(ZenoVisualCard), findsWidgets);
  });

  test('9. Model/domain URL trust: non-media.broka.co.ke URLs are rejected by parser', () {
    final bad = _assetJson('ke_homepage', urlOverride: 'https://evil.example.com/x.webp');
    expect(ZenoVisualAsset.fromJson(bad), isNull);
    final httpBad = _assetJson('ke_homepage', urlOverride: 'http://media.broka.co.ke/img/x.webp');
    expect(ZenoVisualAsset.fromJson(httpBad), isNull);
    final good = ZenoVisualGuide.fromJson(_turnJson(reply: 'x', stage: 'provider_intro', assetId: 'ke_homepage')['visual_guide']);
    expect(good, isNotNull);
    expect(good!.asset!.url, _urls['ke_homepage']);
  });

  testWidgets('10. Unsupported stage answer renders info-gap text without payment claims', (tester) async {
    setFakeRoute((uri) => uri.path == '/zeno/assistant/turn'
        ? _turnJson(
            reply: "My verified reference material doesn't show how Kenya Escrow handles deadline expiry procedures - check its terms on kenyaescrow.com.",
            stage: 'transaction_details', stageIndex: 1, tx: 'product', assetId: null)
        : null);
    await pumpZeno(tester, const ZenoScreen(
      initialQuery: 'What happens when the deadline expires?',
      animateBackground: false,
      visualGuide: ZenoEscrowGuideConfig(providerId: 'kenya_escrow'),
    ));
    expect(find.textContaining("doesn't show how Kenya Escrow handles"), findsOneWidget);
    expect(find.text('Checkpoint one for ke_payment_details'), findsNothing);
    expect(fakeRequests.where((r) => r.uri.path.contains('/mpesa') || r.uri.path.contains('/fund')), isEmpty);
  });

  test('11. ZenoStoredTurn and ZenoChatStore round-trip visual guide metadata and shown asset ids', () async {
    final guideMap = _turnJson(
      reply: 'Payment info with both warnings.',
      stage: 'payment_details', stageIndex: 2, tx: 'product', assetId: 'ke_payment_details',
      warnings: const [
        'KSh 2,500 and KSh 2,681 are demonstration figures from this screenshot, not a live quotation for your deal.',
        'Masked M-Pesa numbers are not payment recipients: 07XX XXX XXX is only a placeholder.',
      ],
    )['visual_guide'] as Map<String, dynamic>;

    final original = ZenoConversation(
      turns: [
        const ZenoStoredTurn(role: 'user', content: 'Show me payment details', clientTurnId: 't-user-1'),
        ZenoStoredTurn(role: 'broker', content: 'Kenya Escrow guide · Payment information\n\nPayment info with both warnings.', visualGuide: guideMap, clientTurnId: 't-b-1'),
      ],
      history: const [
        {'role': 'user', 'content': 'Show me payment details'},
        {'role': 'assistant', 'content': 'Kenya Escrow guide · Payment information'},
      ],
      shownVisualAssetIds: const ['ke_homepage', 'ke_payment_details'],
      savedAt: DateTime.utc(2026, 12, 25, 10, 0),
    );
    final encoded = jsonEncode(original.toJson());
    // References and structured strings only - never inline image bytes.
    expect(encoded.contains('base64'), isFalse);

    final restored = ZenoConversation.fromJson(jsonDecode(encoded) as Map<String, dynamic>);
    expect(restored.shownVisualAssetIds, ['ke_homepage', 'ke_payment_details']);
    final vgRaw = restored.turns[1].visualGuide;
    expect(vgRaw, isNotNull);
    final vg = ZenoVisualGuide.fromJson(vgRaw)!;
    expect(vg.providerId, 'kenya_escrow');
    expect(vg.providerName, 'Kenya Escrow');
    expect(vg.stage, 'payment_details');
    expect(vg.stageIndex, 2);
    expect(vg.transactionType, 'product');
    expect(vg.asset!.id, 'ke_payment_details');
    expect(vg.asset!.url, _urls['ke_payment_details']);
    expect(vg.asset!.warnings, hasLength(2));
    expect(vg.asset!.lookFor, hasLength(2));
    expect(vg.controls.map((c) => c.id), containsAll(<String>['back', 'sees_screen', 'different_screen', 'stuck']));

    // Through real SharedPreferences persistence and ZenoChatStore.load.
    await ZenoChatStore.save('escrow_guide_kenya_escrow', original);
    final loaded = await ZenoChatStore.load('escrow_guide_kenya_escrow');
    expect(loaded, isNotNull);
    expect(loaded!.turns[1].visualGuide, isNotNull);
    expect(loaded.shownVisualAssetIds, ['ke_homepage', 'ke_payment_details']);
    expect(ZenoVisualGuide.fromJson(loaded.turns[1].visualGuide)!.asset!.id, 'ke_payment_details');
  });

  testWidgets('12. Reopening Zeno visual guide restores cards, stage, tx type, controls and dedup ids', (tester) async {
    final replies = [
      _turnJson(
        reply: 'Product details explanation before close.',
        stage: 'transaction_details', stageIndex: 1, tx: 'product', assetId: 'ke_product_details',
        warnings: const ['Duration warning from manifest.', 'Deadline is only the example date.'],
      ),
      _turnJson(
        reply: 'Follow-up on duration without repeating image.',
        stage: 'transaction_details', stageIndex: 1, tx: 'product', assetId: null,
      ),
    ];
    setFakeRoute((uri) {
      if (uri.path == '/zeno/assistant/turn') return replies.removeAt(0);
      return null;
    });

    const config = ZenoEscrowGuideConfig(providerId: 'kenya_escrow', initialTransactionType: 'product');
    await pumpZeno(tester, const ZenoScreen(
      initialQuery: 'Guide me through Kenya Escrow',
      animateBackground: false,
      visualGuide: config,
    ));
    await typeAndSend(tester, 'Can I change the duration?');
    expect(find.textContaining('reference image not repeated'), findsOneWidget);
    final turnsBeforeClose = _turnRequests().length;
    expect(turnsBeforeClose, 2);

    // Persist completion before closing.
    await pumpBounded(tester, 10);

    // Close screen entirely, then reopen as the provider entry point does.
    await tester.pumpWidget(const SizedBox());
    await pumpBounded(tester, 10);
    await pumpZeno(tester, const ZenoScreen(
      initialQuery: 'Guide me through Kenya Escrow',
      animateBackground: false,
      visualGuide: config,
    ));
    await pumpBounded(tester, 20);

    // Restored conversation did not re-send the opener to the server.
    expect(_turnRequests().length, turnsBeforeClose);
    expect(find.textContaining('Follow-up on duration without repeating image.'), findsOneWidget);
    expect(find.textContaining('reference image not repeated'), findsOneWidget);

    // Both stored turns keep their visualGuide, and newest restored card is interactive.
    final cards = tester.widgetList<ZenoVisualCard>(find.byType(ZenoVisualCard)).toList();
    expect(cards, hasLength(2));
    final firstGuide = cards.first.guide;
    expect(firstGuide.providerId, 'kenya_escrow');
    expect(firstGuide.asset!.id, 'ke_product_details');
    expect(firstGuide.asset!.url, _urls['ke_product_details']);
    expect(firstGuide.asset!.warnings, hasLength(2));
    expect(firstGuide.transactionType, 'product');
    expect(firstGuide.controls, isNotEmpty);
    final lastCard = cards.last;
    expect(lastCard.interactive, isTrue);
    expect(lastCard.guide.stage, 'transaction_details');
    expect(lastCard.guide.transactionType, 'product');
    expect(lastCard.guide.controls, isNotEmpty);

    // Sending a control after reopening uses restored stage/tx and shown ids for dedup.
    setFakeRoute((uri) => uri.path == '/zeno/assistant/turn'
        ? _turnJson(reply: 'Back on intro.', stage: 'provider_intro', stageIndex: 0, tx: 'product', assetId: 'ke_homepage')
        : null);
    await tapControl(tester, 'vg-sees_screen');
    final afterReopen = (_turnRequests().last['guide_context'] as Map);
    expect(afterReopen['stage'], 'transaction_details');
    expect(afterReopen['transaction_type'], 'product');
    expect((afterReopen['shown_asset_ids'] as List).cast<String>(), contains('ke_product_details'));
  });

  testWidgets('13. Payment card renders EVERY manifest warning readably on a small Android screen', (tester) async {
    const wDemo = 'KSh 2,500 and KSh 2,681 are demonstration figures from this screenshot, not a live quotation for your deal. Check the provider\'s current pricing and the amounts displayed on your own screen before paying.';
    const wMasked = 'Masked M-Pesa numbers are not payment recipients: 07XX XXX XXX is only a placeholder, never a real phone number. Never send money directly to a seller\'s personal M-Pesa number.';
    final guide = ZenoVisualGuide.fromJson(_turnJson(
      reply: 'Payment info', stage: 'payment_details', stageIndex: 2, assetId: 'ke_payment_details',
      warnings: const [wDemo, wMasked],
    )['visual_guide'])!;

    // 320x640 logical Android viewport, narrow chat bubble width.
    tester.view.physicalSize = const Size(320 * 2, 640 * 2);
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Padding(
          padding: const EdgeInsets.all(8),
          child: ListView(children: [
            Padding(
              padding: const EdgeInsets.only(left: 36, right: 4),
              child: ZenoVisualCard(guide: guide, onAction: (_) {}),
            ),
          ]),
        ),
      ),
    ));
    await pumpBounded(tester, 10);
    await tester.scrollUntilVisible(find.text(wMasked), 200, scrollable: find.byType(Scrollable).first);
    await pumpBounded(tester, 5);

    expect(tester.takeException(), isNull, reason: 'No layout overflow on 320px-wide Android screen');
    expect(find.text(wDemo), findsOneWidget);
    expect(find.text(wMasked), findsOneWidget);
    expect(find.byKey(const Key('visual-card-warning')), findsOneWidget);
    expect(find.byKey(const Key('visual-card-warning-1')), findsOneWidget);
  });

  // The deal room (NegotiateScreen) has its own embedded Zeno, and that is
  // where "Help me pay with escrow" is actually asked from. It used to show
  // only the text walkthrough: the card, its controls and guide_context were
  // wired into the standalone Zeno tab alone.
  testWidgets('14. The deal room renders the visual card and its controls send turns with guide_context',
      (tester) async {
    final intro = _turnJson(
      reply: 'Here is how Kenya Escrow introduces itself.',
      stage: 'provider_intro',
      assetId: 'ke_homepage',
    );
    final next = _turnJson(
      reply: 'Check the transaction details.',
      stage: 'transaction_details',
      stageIndex: 1,
      tx: 'product',
      assetId: 'ke_product_details',
    );
    setFakeRoute((uri) {
      if (uri.host == 'media.broka.co.ke') return null; // image overrides
      final p = uri.path;
      if (p == '/negotiate/listing-1/history') {
        return [
          {'role': 'buyer', 'content': 'Help me pay with escrow', 'via_ai': true, 'id': 'u1'},
          {
            'role': 'broker',
            'content': intro['reply'],
            'id': 'g1',
            'suggestions': intro['suggestions'],
            'visual_guide': intro['visual_guide'],
          },
        ];
      }
      if (p == '/negotiate/message') {
        return {
          'role': 'broker',
          'content': next['reply'],
          'id': 'g2',
          'suggestions': next['suggestions'],
          'visual_guide': next['visual_guide'],
        };
      }
      if (p.startsWith('/negotiate/deal-status')) return {'has_deal': false};
      if (p == '/auth/user/seller-1') return {'id': 'seller-1', 'name': 'Xavier Bravin'};
      return null;
    });

    tester.view.physicalSize = const Size(390 * 2, 844 * 2);
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      onGenerateRoute: (_) => MaterialPageRoute(
        settings: RouteSettings(arguments: {
          'listing': Listing.fromJson({
            ...fakeListingJson(1),
            'listing_type': 'fixed',
            'status': 'active',
          }),
          'role': 'buyer',
        }),
        builder: (_) => const NegotiateScreen(animateBackground: false),
      ),
    ));
    await pumpBounded(tester, 30);

    expect(find.byType(NegotiateScreen), findsOneWidget);
    expect(find.byType(ZenoVisualCard), findsOneWidget);
    expect(find.byKey(const ValueKey('vg-continue')), findsOneWidget);
    expect(imageCalls, contains(_urls['ke_homepage']),
        reason: 'the reference screenshot renders inside the deal room');

    await tester.ensureVisible(find.byKey(const ValueKey('vg-continue')).last);
    await pumpBounded(tester, 5);
    await tester.tap(find.byKey(const ValueKey('vg-continue')).last);
    await pumpBounded(tester, 60);

    final sent = fakeRequests.lastWhere((r) => r.uri.path == '/negotiate/message').json as Map;
    expect(sent['content'], 'Continue', reason: 'the control goes through the room\'s send path');
    final ctx = sent['guide_context'] as Map;
    expect(ctx['provider_id'], 'kenya_escrow');
    expect(ctx['visual_guide'], isTrue);
    expect(ctx['active'], isTrue);
    expect(ctx['stage'], 'provider_intro');
    expect((ctx['shown_asset_ids'] as List).cast<String>(), contains('ke_homepage'));

    // The reply's card takes over: new stage, new screenshot, its own Back.
    expect(find.byType(ZenoVisualCard), findsWidgets);
    expect(find.text('Kenya Escrow · Transaction details'), findsOneWidget,
        reason: 'the newest card is the next stage');
    expect(find.text('Stage 2 of 3'), findsOneWidget);
    expect(imageCalls, contains(_urls['ke_product_details']));
    expect(find.byKey(const ValueKey('vg-back')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('15. Standalone escrow guide with no deal asks which deal, then opens that room to continue',
      (tester) async {
    setFakeRoute((uri) {
      if (uri.host == 'media.broka.co.ke') return null; // image overrides
      if (uri.path == '/zeno/assistant/turn') {
        return {
          'reply': 'Is it your ongoing negotiation with Xavier concerning the Xpon router?',
          'action': {
            'type': 'OPEN_CHAT',
            'choices': [
              {
                'listing_id': 'listing-7', 'listing_name': 'Xpon router', 'peer_id': 'seller-7',
                'peer_name': 'Xavier Njoroge', 'role': 'buyer', 'buyer_id': 'buyer-1',
              },
            ],
            'requires_confirmation': true,
            'start_escrow_guide': true,
            'choices_title': 'Which deal should I guide you through?',
          },
          'source': 'rules',
        };
      }
      return null;
    });

    const config = ZenoEscrowGuideConfig(providerId: 'kenya_escrow');
    final opened = <Map<String, Object?>>[];
    tester.view.physicalSize = const Size(390 * 2, 844 * 2);
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      debugShowCheckedModeBanner: false,
      home: const ZenoScreen(
        initialQuery: 'Guide me through Kenya Escrow',
        animateBackground: false,
        visualGuide: config,
      ),
      onGenerateRoute: (s) {
        if (s.name == '/negotiate') {
          opened.add(Map<String, Object?>.from(s.arguments as Map));
          return MaterialPageRoute(
              settings: s, builder: (_) => const Scaffold(body: Text('negotiate room')));
        }
        return null;
      },
    ));
    await pumpBounded(tester, 45);

    // No deal was sent: no visual card, only the question and the deals.
    expect(find.byType(ZenoVisualCard), findsNothing);
    final ctx = _turnRequests().single['guide_context'] as Map;
    expect(ctx['provider_id'], 'kenya_escrow');
    expect(ctx.containsKey('deal'), isFalse);
    expect(find.text('Which deal should I guide you through?'), findsOneWidget);
    expect(find.text('Xavier Njoroge'), findsOneWidget);
    expect(find.text('Xpon router'), findsOneWidget);

    await tester.tap(find.text('Xavier Njoroge'));
    await pumpBounded(tester, 25);
    expect(opened, hasLength(1));
    expect(opened.single['listingId'], 'listing-7');
    expect(opened.single['role'], 'buyer');
    expect(opened.single['buyer_id'], 'buyer-1');
    expect(opened.single['startEscrowGuide'], isTrue,
        reason: 'the chosen room continues the visual guide with the deal in front of it');
  });

  testWidgets('16. A deal chosen for escrow guidance opens its room and continues the guide there',
      (tester) async {
    final intro = _turnJson(
      reply: 'Let us set up your Xpon router deal.',
      stage: 'provider_intro',
      assetId: 'ke_homepage',
    );
    setFakeRoute((uri) {
      if (uri.host == 'media.broka.co.ke') return null; // image overrides
      final p = uri.path;
      if (p == '/negotiate/listing-1/history') return [];
      if (p == '/negotiate/message') {
        return {
          'role': 'broker', 'content': intro['reply'], 'id': 'g1',
          'suggestions': intro['suggestions'], 'visual_guide': intro['visual_guide'],
        };
      }
      if (p.startsWith('/negotiate/deal-status')) return {'has_deal': false};
      if (p == '/auth/user/seller-1') return {'id': 'seller-1', 'name': 'Xavier Bravin'};
      return null;
    });

    tester.view.physicalSize = const Size(390 * 2, 844 * 2);
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      onGenerateRoute: (_) => MaterialPageRoute(
        settings: RouteSettings(arguments: {
          'listing': Listing.fromJson({
            ...fakeListingJson(1),
            'listing_type': 'fixed',
            'status': 'active',
          }),
          'role': 'buyer',
          'startEscrowGuide': true,
        }),
        builder: (_) => const NegotiateScreen(animateBackground: false),
      ),
    ));
    await pumpBounded(tester, 40);

    final sent = fakeRequests.firstWhere((r) => r.uri.path == '/negotiate/message').json as Map;
    expect(sent['intent'], 'escrow_guide', reason: 'the room continues the guide on arrival');
    expect(sent['listing_id'], 'listing-1');
    expect(sent['content'], zenoEscrowPrompt);
    expect(find.byType(ZenoVisualCard), findsOneWidget);
    expect(find.text('Kenya Escrow · Introduction'), findsOneWidget);
    expect(imageCalls, contains(_urls['ke_homepage']));
    expect(tester.takeException(), isNull);
  });
}

/// Wraps the fake backend HttpClient and serves real PNG bytes for R2 guide URLs.
class _GuideImageOverrides extends HttpOverrides {
  _GuideImageOverrides(this.inner, this.bytes, this.calls, this.failures);
  final HttpOverrides inner;
  final Uint8List Function() bytes;
  final List<String> calls;
  final Set<String> failures;

  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      _GuideImageClient(inner.createHttpClient(context), bytes, calls, failures);
}

class _GuideImageClient implements HttpClient {
  _GuideImageClient(this.inner, this.bytes, this.calls, this.failures);
  final HttpClient inner;
  final Uint8List Function() bytes;
  final List<String> calls;
  final Set<String> failures;

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) async {
    if (url.host == 'media.broka.co.ke') {
      calls.add(url.toString());
      return _ImgReq(url, bytes(), failures.contains(url.toString()));
    }
    return inner.openUrl(method, url);
  }

  @override
  Future<HttpClientRequest> getUrl(Uri url) => openUrl('GET', url);

  @override
  bool autoUncompress = true;
  @override
  Duration idleTimeout = const Duration(seconds: 15);
  @override
  Duration? connectionTimeout;
  @override
  int? maxConnectionsPerHost;
  @override
  String? userAgent;

  @override
  void close({bool force = false}) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FixedSafePaymentRepo extends SafePaymentRepository {
  _FixedSafePaymentRepo(this.info);
  final SafePaymentInfo info;
  @override
  Future<SafePaymentInfo?> fetch() async => info;
}

class _ImgReq implements HttpClientRequest {
  _ImgReq(this.uri, this.data, this.fail);
  @override
  final Uri uri;
  final List<int> data;
  final bool fail;
  @override
  final HttpHeaders headers = _ImgHeaders();

  @override
  Future<HttpClientResponse> close() async => _ImgRes(data, fail);
  @override
  void add(List<int> bytes) {}
  @override
  Future<void> addStream(Stream<List<int>> stream) => stream.drain();
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _ImgHeaders implements HttpHeaders {
  final Map<String, List<String>> _m = {};
  @override
  void set(Object name, Object value, {bool preserveHeaderCase = false}) {
    _m[name.toString()] = ['$value'];
  }
  @override
  void add(Object name, Object value, {bool preserveHeaderCase = false}) => set(name, value);
  @override
  List<String>? operator [](String name) => _m[name];
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _ImgRes extends Stream<List<int>> implements HttpClientResponse {
  _ImgRes(this.data, this.fail);
  final List<int> data;
  final bool fail;
  @override
  int get statusCode => fail ? 404 : 200;
  @override
  String get reasonPhrase => fail ? 'Not Found' : 'OK';
  @override
  int get contentLength => data.length;
  @override
  HttpClientResponseCompressionState get compressionState =>
      HttpClientResponseCompressionState.notCompressed;
  @override
  HttpHeaders get headers => _ImgHeaders()..set('content-type', 'image/webp');
  @override
  StreamSubscription<List<int>> listen(void Function(List<int>)? onData,
          {Function? onError, void Function()? onDone, bool? cancelOnError}) =>
      Stream.fromIterable([data]).listen(onData, onError: onError, onDone: onDone, cancelOnError: cancelOnError);
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
