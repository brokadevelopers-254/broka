// Stage 2 integration regression tests for Flutter escrow Zeno entry points:
// unified provider activation, general provider selection, non-Kenya-Escrow
// isolation, product/service illustrations, deal context, guest sign-in and
// no-provider selection journey, follow-up continuity, and image recovery.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:broka/core/network/api_client.dart';
import 'package:broka/core/utils/result.dart';
import 'package:broka/features/safe_payment/escrow_services_screen.dart';
import 'package:broka/features/safe_payment/preparation/preparation_context_repository.dart';
import 'package:broka/features/safe_payment/provider_comparison_screen.dart';
import 'package:broka/features/safe_payment/provider_directory.dart';
import 'package:broka/features/safe_payment/provider_directory_repository.dart';
import 'package:broka/features/safe_payment/safe_payment.dart';
import 'package:broka/features/zeno_assistant/domain/zeno_visual_guide.dart';
import 'package:broka/features/zeno_assistant/presentation/zeno_visual_card.dart';
import 'package:broka/features/zeno_assistant/zeno_voice_sound.dart';
import 'package:broka/screens/zeno_screen.dart';
import 'package:broka/services/api_service.dart';
import 'package:broka/services/zeno_chat_store.dart';
import 'package:broka/widgets/chat_parts.dart';

import 'support/fake_api.dart';
import 'package:broka/features/safe_payment/preparation/deal_context.dart';

const _urls = {
  'ke_homepage': 'https://media.broka.co.ke/img/escrow_guides/01-homepage-example.webp',
  'ke_product_details': 'https://media.broka.co.ke/img/escrow_guides/02-product-details-airtel-router.webp',
  'ke_service_details': 'https://media.broka.co.ke/img/escrow_guides/03-service-details-logo-design.webp',
};

Map<String, dynamic> _assetJson(String id) {
  final meta = {
    'ke_homepage': ('provider_intro', 'all', 'Kenya Escrow homepage'),
    'ke_product_details': ('transaction_details', 'product', 'Transaction details — product example'),
    'ke_service_details': ('transaction_details', 'service', 'Transaction details — service example'),
  }[id]!;
  return {
    'id': id,
    'url': _urls[id],
    'title': meta.$3,
    'caption': 'Reference screenshot of ${meta.$3}',
    'purpose': meta.$3,
    'stage': meta.$1,
    'transaction_type': meta.$2,
    'width': 1000,
    'height': 1500,
    'look_for': ['Checkpoint one for $id'],
    'next_action': 'Next action explanation for $id',
    'warnings': ['Warning for $id'],
  };
}

Map<String, dynamic> _vgReply({
  required String reply,
  String stage = 'provider_intro',
  int stageIndex = 0,
  String? tx,
  String? assetId = 'ke_homepage',
  String providerId = 'kenya_escrow',
}) {
  final label = stage == 'provider_intro'
      ? 'Introduction'
      : stage == 'transaction_details'
          ? 'Transaction details'
          : 'Payment information';
  return {
    'reply': 'Kenya Escrow guide · $label\n\n$reply',
    'action': null,
    'source': 'rules',
    'suggestions': ['What happens next?'],
    'visual_guide': {
      'provider_id': providerId,
      'provider_name': providerId == 'kenya_escrow' ? 'Kenya Escrow' : providerId,
      'website': '',
      'stage': stage,
      'stage_index': stageIndex,
      'stage_count': 4,
      'stage_label': label,
      if (tx != null) 'transaction_type': tx,
      'controls': [
        if (stageIndex > 0) {'id': 'back', 'label': 'Back', 'message': 'Back'},
        {'id': 'continue', 'label': 'Continue', 'message': 'Continue'},
        {'id': 'sees_screen', 'label': 'I can see this screen', 'message': 'I can see this screen'},
      ],
      'asset': assetId == null ? null : _assetJson(assetId),
    },
  };
}

Map<String, dynamic> _walkReply(String provider) => {
      'reply': 'Step 1 of 7 · Buying with $provider\n\nAgree on the item and price first.',
      'action': null,
      'source': 'rules',
      'suggestions': ["I'm buying"],
    };

List<Map> _turnRequests() => [
      for (final r in fakeRequests)
        if (r.uri.path == '/zeno/assistant/turn') (r.json as Map),
    ];

SafePaymentInfo _safeInfo() => SafePaymentInfo.fromJson(
    _jsonFile('test/fixtures/safe_payment.json'));

ProviderDirectory _directory() => ProviderDirectory.tryParse(
    _jsonFile('test/fixtures/directory_plain.json'), fetchedAt: DateTime.utc(2026, 12, 1))!;

Map<String, dynamic> _jsonFile(String path) =>
    jsonDecode(File(path).readAsStringSync()) as Map<String, dynamic>;

class _FixedSafeRepo extends SafePaymentRepository {
  _FixedSafeRepo(this.info);
  final SafePaymentInfo info;
  @override
  Future<SafePaymentInfo?> fetch() async => info;
}

class _FixedDirRepo extends ProviderDirectoryRepository {
  _FixedDirRepo(this.dir);
  final ProviderDirectory dir;
  @override
  Future<Result<ProviderDirectory>> fetch({DirectoryQuery query = const DirectoryQuery(), bool forceRefresh = false}) async =>
      Success(dir);
}

class _ImgOverrides extends HttpOverrides {
  _ImgOverrides(this.inner, this.bytes, this.calls, this.failures);
  final HttpOverrides inner;
  final List<int> Function() bytes;
  final List<String> calls;
  final Set<String> failures;

  @override
  HttpClient createHttpClient(SecurityContext? context) => _ImgClient(inner.createHttpClient(context), bytes, calls, failures);

}

class _ImgClient implements HttpClient {
  _ImgClient(this.inner, this.bytes, this.calls, this.failures);
  final HttpClient inner;
  final List<int> Function() bytes;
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
  HttpClientResponseCompressionState get compressionState => HttpClientResponseCompressionState.notCompressed;
  @override
  HttpHeaders get headers => _ImgHeaders()..set('content-type', 'image/webp');
  @override
  StreamSubscription<List<int>> listen(void Function(List<int>)? onData,
          {Function? onError, void Function()? onDone, bool? cancelOnError}) =>
      Stream.fromIterable([data]).listen(onData, onError: onError, onDone: onDone, cancelOnError: cancelOnError);
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final List<String> chosenOptions = [];
Future<void> _recordChosenOption(ZenoEscrowProviderOption opt) async {
  chosenOptions.add(opt.id);
}

void main() {
  late HttpOverrides baseOverrides;
  final imageCalls = <String>[];
  final failingImages = <String>{};
  List<int>? pngBytes;

  setUpAll(() async {
    installFakeApi();
    baseOverrides = HttpOverrides.current!;
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    for (final name in ['xyz.luan/audioplayers', 'xyz.luan/audioplayers.global', 'com.llfbandit.record/messages']) {
      messenger.setMockMethodCallHandler(MethodChannel(name), (_) async => null);
    }
    messenger.setMockMethodCallHandler(const MethodChannel('plugins.flutter.io/url_launcher'), (call) async => true);
    messenger.setMockMethodCallHandler(const MethodChannel('plugins.flutter.io/path_provider'), (call) async => Directory.systemTemp.path);
    final recorder = ui.PictureRecorder();
    ui.Canvas(recorder).drawRect(const ui.Rect.fromLTWH(0, 0, 100, 150), ui.Paint()..color = const Color(0xFF1D4E5F));
    final img = await recorder.endRecording().toImage(100, 150);
    pngBytes = (await img.toByteData(format: ui.ImageByteFormat.png))!.buffer.asUint8List();
    HttpOverrides.global = _ImgOverrides(baseOverrides, () => pngBytes!, imageCalls, failingImages);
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
    await ZenoChatStore.clear('escrow_guide_kenya_escrow');
    await ZenoChatStore.clear('escrow_guide_aminitrust');
  });

  tearDown(() {
    setFakeRoute(null);
    HttpOverrides.global = _ImgOverrides(baseOverrides, () => pngBytes!, imageCalls, failingImages);
  });

  Future<void> pumpBounded(WidgetTester tester, [int count = 35]) async {
    for (var i = 0; i < count; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> setPhone(WidgetTester tester) async {
    tester.view.physicalSize = const Size(390 * 2, 844 * 2);
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.reset);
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

  Future<void> openEscrowServices(WidgetTester tester) async {
    await setPhone(tester);
    await tester.pumpWidget(MaterialApp(
      home: EscrowServicesScreen(repository: _FixedSafeRepo(_safeInfo())),
    ));
    await pumpBounded(tester, 25);
  }

  Future<void> tapCardZeno(WidgetTester tester, String id) async {
    final f = find.byKey(ValueKey('zeno-$id'));
    await tester.scrollUntilVisible(f, 250, scrollable: find.byType(Scrollable).first, maxScrolls: 60);
    await tester.ensureVisible(f);
    await pumpBounded(tester, 5);
    await tester.tap(f, warnIfMissed: false);
    await pumpBounded(tester, 50);
  }

  group('activation rules', () {
    test('no provider never defaults to Kenya Escrow; canonical ids resolve', () {
      expect(ZenoEscrowGuideConfig.activate(providerId: null), isNull);
      expect(ZenoEscrowGuideConfig.activate(providerId: ''), isNull);
      final ke = ZenoEscrowGuideConfig.activate(providerId: 'kenyaescrow', prompt: 'Help me pay with escrow')!;
      expect(ke.providerId, 'kenya_escrow');
      expect(ke.usesVisualEngine, isTrue);
      expect(ke.opener, 'Guide me through Kenya Escrow');
      final keDomain = ZenoEscrowGuideConfig.activate(providerId: '', providerDomain: 'kenyaescrow.com')!;
      expect(keDomain.usesVisualEngine, isTrue);
      final k = ZenoEscrowGuideConfig.activate(providerId: 'aminitrust', providerName: 'AminiTrust', prompt: 'Walk me through paying with AminiTrust')!;
      expect(k.providerId, 'aminitrust');
      expect(k.usesVisualEngine, isFalse);
      expect(k.opener, 'Walk me through paying with AminiTrust');
    });

    test('typed provider matching never guesses on ambiguity', () {
      const options = [
        ZenoEscrowProviderOption(id: 'kenyaescrow', name: 'Kenya Escrow'),
        ZenoEscrowProviderOption(id: 'aminitrust', name: 'AminiTrust'),
      ];
      expect(ZenoEscrowProviderOption.match('AminiTrust', options)?.id, 'aminitrust');
      expect(ZenoEscrowProviderOption.match('Tell me about AminiTrust', options)?.id, 'aminitrust');
      expect(ZenoEscrowProviderOption.match('Kenya Escrow or AminiTrust?', options), isNull);
      expect(ZenoEscrowProviderOption.match('How do fees work?', options), isNull);
    });
  });

  testWidgets('1. General escrow entry establishes provider first, never assumes Kenya Escrow', (tester) async {
    setFakeRoute((uri) {
      if (uri.path == '/zeno/assistant/turn') {
        return _vgReply(reply: 'Kenya Escrow start here.', stage: 'provider_intro', assetId: 'ke_homepage');
      }
      return null;
    });
    await openEscrowServices(tester);

    // Tap hero general Zeno button.
    final hero = find.text('Let Zeno guide me, step by step');
    await tester.ensureVisible(hero.first);
    await pumpBounded(tester, 10);
    await tester.tap(hero.first);
    await pumpBounded(tester, 45);

    final screen = tester.widget<ZenoScreen>(find.byType(ZenoScreen));
    expect(screen.escrowProviderSelection, isTrue);
    expect(screen.visualGuide, isNull);
    expect(_turnRequests(), isEmpty, reason: 'no silent opener sent before a provider is chosen');
    expect(find.byType(ZenoVisualCard), findsNothing);
    expect(find.textContaining('Which escrow service would you like guidance for?'), findsWidgets);
    expect(find.byKey(const ValueKey('zeno-provider-option-kenya_escrow')), findsOneWidget);
    expect(find.byKey(const ValueKey('zeno-provider-option-aminitrust')), findsOneWidget);

    // Choosing Kenya Escrow switches into its visual-guide room through the same mechanism.
    await tester.tap(find.byKey(const ValueKey('zeno-provider-option-kenya_escrow')));
    await pumpBounded(tester, 55);
    final chosen = tester.widget<ZenoScreen>(find.byType(ZenoScreen));
    expect(chosen.visualGuide?.providerId, 'kenya_escrow');
    expect(_turnRequests(), hasLength(1));
    expect(_turnRequests().first['message'], 'Guide me through Kenya Escrow');
    expect((_turnRequests().first['guide_context'] as Map)['provider_id'], 'kenya_escrow');
    expect(find.byType(ZenoVisualCard), findsOneWidget);
    expect(imageCalls, contains(_urls['ke_homepage']));
  });

  testWidgets('2. Kenya Escrow-specific entry launches Kenya Escrow visual guide config and R2 card', (tester) async {
    setFakeRoute((uri) {
      if (uri.path == '/zeno/assistant/turn') {
        return _vgReply(reply: 'Homepage guide.', stage: 'provider_intro', assetId: 'ke_homepage');
      }
      return null;
    });
    await openEscrowServices(tester);
    await tapCardZeno(tester, 'kenyaescrow');

    final s = tester.widget<ZenoScreen>(find.byType(ZenoScreen));
    expect(s.visualGuide?.usesVisualEngine, isTrue);
    expect(s.visualGuide?.providerId, 'kenya_escrow');
    final reqs = _turnRequests();
    expect(reqs, hasLength(1));
    expect((reqs.first['guide_context'] as Map)['provider_id'], 'kenya_escrow');
    expect(imageCalls, contains(_urls['ke_homepage']));
    expect(imageCalls.where(_urls.values.contains).toSet(), {_urls['ke_homepage']});
    expect(find.byType(ZenoVisualCard), findsOneWidget);
  });

  testWidgets('3. Another provider entry never shows Kenya Escrow illustrations or sends guide_context', (tester) async {
    setFakeRoute((uri) {
      if (uri.path == '/zeno/assistant/turn') {
        // Simulate a misbehaving server attaching a KE card to a AminiTrust turn.
        return {
          ..._walkReply('AminiTrust'),
          'visual_guide': _vgReply(reply: 'x', assetId: 'ke_homepage')['visual_guide'],
        };
      }
      return null;
    });
    await openEscrowServices(tester);
    await tapCardZeno(tester, 'aminitrust');

    final s = tester.widget<ZenoScreen>(find.byType(ZenoScreen));
    expect(s.visualGuide?.providerId, 'aminitrust');
    expect(s.visualGuide?.usesVisualEngine, isFalse);
    final reqs = _turnRequests();
    expect(reqs, hasLength(1));
    expect(reqs.first['message'], 'Walk me through paying with AminiTrust');
    expect(reqs.first['guide_context'], isNull);
    expect(find.byType(ZenoVisualCard), findsNothing);
    expect(imageCalls.where(_urls.values.contains), isEmpty);
    expect(find.textContaining('Buying with AminiTrust'), findsWidgets);
  });

  testWidgets('3b. Provider comparison card Zeno uses the same activation (KE visual, AminiTrust walkthrough)', (tester) async {
    setFakeRoute((uri) {
      if (uri.path == '/zeno/assistant/turn') {
        final b = (fakeRequests.last.json as Map)['message'];
        if (b == 'Walk me through paying with AminiTrust') return _walkReply('AminiTrust');
        return _vgReply(reply: 'KE card.', stage: 'provider_intro', assetId: 'ke_homepage');
      }
      return null;
    });
    await setPhone(tester);
    final dir = _directory();
    await tester.pumpWidget(MaterialApp(
      home: ProviderComparisonScreen(
        repository: _FixedDirRepo(dir),
        debounce: const Duration(milliseconds: 10),
        clock: () => DateTime.utc(2026, 12, 1),
      ),
    ));
    await pumpBounded(tester, 25);

    final aminitrustBtn = find.text('Ask Zeno about AminiTrust');
    await tester.scrollUntilVisible(aminitrustBtn, 300, scrollable: find.byType(Scrollable).first, maxScrolls: 80);
    await tester.ensureVisible(aminitrustBtn);
    await pumpBounded(tester, 10);
    await tester.tap(aminitrustBtn);
    await pumpBounded(tester, 45);

    expect(tester.widget<ZenoScreen>(find.byType(ZenoScreen)).visualGuide?.providerId, 'aminitrust');
    expect(_turnRequests().single['guide_context'], isNull);
    expect(find.byType(ZenoVisualCard), findsNothing);
    expect(imageCalls.where(_urls.values.contains), isEmpty);
  });

  testWidgets('4 & 5. Product and service transactions pick matching R2 illustrations and keep type state', (tester) async {
    final replies = [
      _vgReply(reply: 'Start.', stage: 'provider_intro', assetId: 'ke_homepage'),
      _vgReply(reply: 'Router fields.', stage: 'transaction_details', stageIndex: 1, tx: 'product', assetId: 'ke_product_details'),
      _vgReply(reply: 'Logo fields.', stage: 'transaction_details', stageIndex: 1, tx: 'service', assetId: 'ke_service_details'),
      _vgReply(reply: 'Service continue.', stage: 'transaction_details', stageIndex: 1, tx: 'service', assetId: null),
    ];
    setFakeRoute((uri) => uri.path == '/zeno/assistant/turn' ? replies.removeAt(0) : null);
    await openEscrowServices(tester);
    await tapCardZeno(tester, 'kenyaescrow');
    expect(find.byType(ZenoVisualCard), findsOneWidget);

    await typeAndSend(tester, "I'm buying an Airtel router");
    expect(imageCalls, contains(_urls['ke_product_details']));
    final cards1 = tester.widgetList<ZenoVisualCard>(find.byType(ZenoVisualCard)).toList();
    expect(cards1.last.guide.transactionType, 'product');
    expect(cards1.last.guide.asset?.id, 'ke_product_details');

    await typeAndSend(tester, "I'm paying a designer to make a logo");
    expect(imageCalls, contains(_urls['ke_service_details']));
    final cards2 = tester.widgetList<ZenoVisualCard>(find.byType(ZenoVisualCard)).toList();
    expect(cards2.last.guide.transactionType, 'service');
    expect(cards2.last.guide.asset?.id, 'ke_service_details');

    // Follow-up via Continue control keeps service transaction_type.
    final cont = find.byKey(const ValueKey('vg-continue')).last;
    await tester.ensureVisible(cont);
    await tester.tap(cont);
    await pumpBounded(tester, 45);
    final lastCtx = _turnRequests().last['guide_context'] as Map;
    expect(lastCtx['transaction_type'], 'service');
    expect(lastCtx['stage'], 'transaction_details');
  });

  testWidgets('6. Existing deal context is retained, with counterparty details never sent', (tester) async {
    setFakeRoute((uri) => uri.path == '/zeno/assistant/turn'
        ? _vgReply(reply: 'Tailored to router.', stage: 'transaction_details', stageIndex: 1, tx: 'product', assetId: 'ke_product_details')
        : null);
    await openEscrowServices(tester);
    // Open Zeno general with deal context (no provider selected) -> pick KE -> deal reaches guide_context.
    final keInfo = _safeInfo();
    final ctx = tester.element(find.byType(EscrowServicesScreen));
    unawaited(openZenoEscrowGuide(
      ctx,
      dealContext: const EscrowDealContext(
        dealId: 'deal-99',
        listingId: 'listing-7',
        counterpartyName: 'Arnold Mwangi',
        counterpartyPhone: '0712345678',
        itemDescription: 'Airtel 4G router',
        agreedAmount: 4800,
        currency: 'KES',
        role: 'buyer',
        isExisting: true,
      ),
      providerOptions: [
        for (final p in keInfo.providers) ZenoEscrowProviderOption(id: p.id, name: p.name, domain: p.officialDomain),
      ],
    ));
    await pumpBounded(tester, 40);
    await tester.tap(find.byKey(const ValueKey('zeno-provider-option-kenya_escrow')));
    await pumpBounded(tester, 50);

    expect(_turnRequests(), isNotEmpty);
    for (final body in _turnRequests()) {
      final ctxMap = body['guide_context'] as Map;
      final d = ctxMap['deal'] as Map;
      expect(d['item_description'], 'Airtel 4G router');
      expect(d['agreed_amount'], 4800);
      expect(d['currency'], 'KES');
      expect(d['role'], 'buyer');
      expect(body.toString().contains('0712345678'), isFalse);
      expect(body.toString().contains('Arnold'), isFalse);
      expect(body.toString().contains('deal-99'), isFalse);
    }
  });

  testWidgets('7. Guest without selected provider sees sign-in gate, and general room types provider or ordinary question', (tester) async {
    // Part A: signed-out guest tapping general Zeno on Flutter is asked to sign in (existing policy), not sent to KE.
    SharedPreferences.setMockInitialValues({});
    await ApiService.loadSavedSession();
    await apiClient.loadToken();
    ApiService.currentUserId = null;
    expect(ApiService.isLoggedIn, isFalse);

    await setPhone(tester);
    await tester.pumpWidget(MaterialApp(
      routes: {'/auth': (_) => const Scaffold(body: Text('Auth screen'))},
      home: EscrowServicesScreen(repository: _FixedSafeRepo(_safeInfo())),
    ));
    await pumpBounded(tester, 25);
    final hero = find.text('Let Zeno guide me, step by step');
    await tester.ensureVisible(hero.first);
    await pumpBounded(tester, 10);
    await tester.tap(hero.first);
    await pumpBounded(tester, 30);
    expect(find.byType(ZenoScreen), findsNothing);
    expect(_turnRequests(), isEmpty);

    // Part B: general Zeno room (provider selection) also accepts a typed provider name via same mechanism,
    // and lets an unmatched question go to ordinary conversational Zeno without guide_context.
    SharedPreferences.setMockInitialValues({'auth_token': 'tok-buyer', 'user_id': 'buyer-1'});
    await ApiService.loadSavedSession();
    await apiClient.loadToken();
    chosenOptions.clear();
    setFakeRoute((uri) {
      if (uri.path == '/zeno/assistant/turn') {
        return {'reply': 'General escrow fees depend on the provider.', 'action': null, 'suggestions': <String>[], 'source': 'rules'};
      }
      return null;
    });
    // Unmount Part A (including its open auth bottom sheet) before Part B.
    await tester.pumpWidget(const SizedBox());
    await pumpBounded(tester, 15);
    await setPhone(tester);
    await tester.pumpWidget(const MaterialApp(
      home: ZenoScreen(
        animateBackground: false,
        escrowProviderSelection: true,
        escrowProviderOptions: [
          ZenoEscrowProviderOption(id: 'kenyaescrow', name: 'Kenya Escrow'),
          ZenoEscrowProviderOption(id: 'aminitrust', name: 'AminiTrust'),
        ],
        onEscrowProviderChosen: _recordChosenOption,
      ),
    ));
    await pumpBounded(tester, 30);
    expect(find.byType(ZenoScreen), findsOneWidget);

    // Ordinary question: falls through to conversational Zeno, no provider assumed.
    await typeAndSend(tester, 'How do fees work?');
    expect(chosenOptions, isEmpty);
    expect(_turnRequests(), hasLength(1));
    expect(_turnRequests().first['guide_context'], isNull);
    expect(find.textContaining('General escrow fees depend on the provider.'), findsWidgets);

    // Typed provider name: activates AminiTrust via callback.
    await typeAndSend(tester, 'AminiTrust');
    expect(chosenOptions, ['aminitrust']);
  });

  testWidgets('8. Follow-up question after an image preserves visual state, and image failure offers Retry', (tester) async {
    final replies = [
      _vgReply(reply: 'Homepage shown.', stage: 'provider_intro', assetId: 'ke_homepage'),
      _vgReply(reply: 'Answer while staying on stage.', stage: 'provider_intro', assetId: null),
    ];
    setFakeRoute((uri) => uri.path == '/zeno/assistant/turn' ? replies.removeAt(0) : null);

    // Fail homepage first to verify recovery option in the live ZenoScreen chat.
    failingImages.add(_urls['ke_homepage']!);
    await openEscrowServices(tester);
    await tapCardZeno(tester, 'kenyaescrow');

    // Wait for image errorBuilder (real async decode).
    await tester.runAsync(() async {
      await Future<void>.delayed(const Duration(milliseconds: 400));
    });
    await pumpBounded(tester, 15);
    expect(find.textContaining("Reference image couldn't load"), findsOneWidget);
    expect(find.byKey(const Key('visual-card-image-retry')), findsOneWidget);

    // Retry after image becomes reachable: fresh key re-fetches and renders.
    failingImages.clear();
    await tester.tap(find.byKey(const Key('visual-card-image-retry')));
    await tester.runAsync(() async {
      await Future<void>.delayed(const Duration(milliseconds: 400));
    });
    await pumpBounded(tester, 15);
    expect(imageCalls.length, greaterThan(1));

    // Follow-up question preserves guide_context and keeps card state (asset null dedup).
    await typeAndSend(tester, 'What happens if the seller refuses to deliver?');
    expect(_turnRequests(), hasLength(2));
    final ctx = _turnRequests().last['guide_context'] as Map;
    expect(ctx['provider_id'], 'kenya_escrow');
    expect(ctx['stage'], 'provider_intro');
    expect((ctx['shown_asset_ids'] as List).contains('ke_homepage'), isTrue);
    final cards = tester.widgetList<ZenoVisualCard>(find.byType(ZenoVisualCard)).toList();
    expect(cards, hasLength(2));
    expect(cards.last.guide.asset, isNull);
    expect(cards.last.guide.stage, 'provider_intro');
    expect(cards.first.guide.asset?.id, 'ke_homepage');
    expect(find.textContaining('Answer while staying on stage.'), findsOneWidget);
  });
}
