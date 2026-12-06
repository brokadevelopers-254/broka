// Paying safely while BROKA handles no deal payments (backend:
// GET /pricing/safe-payment). The pay button must lead to escrow and advice,
// not to a payment form the server refuses; the escrow services must be
// marked as independent, and Zeno offered to guide; and the explainer must
// stop describing a payment buyers can't make - including while it is
// still finding out.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:broka/features/safe_payment/payments_shown.dart';
import 'package:broka/core/utils/result.dart';
import 'package:broka/features/escrow/data/repositories/escrow_repository.dart';
import 'package:broka/features/escrow/presentation/escrow_actions.dart';
import 'package:broka/features/safe_payment/escrow_callout.dart';
import 'package:broka/features/safe_payment/escrow_services_screen.dart';
import 'package:broka/features/safe_payment/safe_payment.dart';
import 'package:broka/screens/auction_screen.dart';
import 'package:broka/screens/how_broka_works_screen.dart';
import 'package:broka/services/api_service.dart';

import 'support/fake_api.dart';

const _info = SafePaymentInfo(
  inAppPayments: false,
  message: 'Paying through BROKA is paused.',
  advice: ['Meet in a busy public place and check the item works before you pay.'],
  providers: [EscrowProvider(name: 'Kenya Escrow', url: 'https://www.kenyaescrow.com', note: 'Holds the money.')],
  disclaimer: "These are independent services. BROKA doesn't run them.",
);

class _FakeSafePayment extends SafePaymentRepository {
  _FakeSafePayment(this.info);
  final SafePaymentInfo? info;

  @override
  Future<SafePaymentInfo?> fetch() async => info;
}

class _PaymentsOff extends EscrowRepository {
  @override
  Future<Result<Map<String, dynamic>>> feeQuote(String dealId, {double? amount}) async =>
      const Failure('Paying through BROKA is paused.', statusCode: 409, code: paymentsOffCode);
}

void main() {
  // Written for a build that shows payments. The default build hides them
  // (payments_shown.dart): see the "payments hidden" tests.
  setUpAll(() => paymentsShown = true);
  tearDownAll(() => paymentsShown = false);

  setUpAll(installFakeApi);

  testWidgets('the pay button opens the safe-paying advice instead of a payment form', (tester) async {
    bool? opened;
    await tester.pumpWidget(MaterialApp(
      home: Builder(builder: (context) => Scaffold(
        body: ElevatedButton(
          onPressed: () async => opened = await showEscrowPayDialog(context,
              dealId: 'd1', repository: _PaymentsOff(), safePayment: _FakeSafePayment(_info)),
          child: const Text('open'),
        ),
      )),
    ));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    expect(find.text('Pay safely with escrow'), findsOneWidget);
    expect(find.text('Kenya Escrow'), findsOneWidget);
    expect(find.textContaining('independent'), findsOneWidget);
    expect(find.text('Let Zeno guide me, step by step'), findsOneWidget);
    expect(find.byType(TextField), findsNothing, reason: 'no payment form');

    await tester.tapAt(const Offset(10, 10)); // dismiss the sheet
    await tester.pumpAndSettle();
    expect(opened, isFalse);
  });

  testWidgets('a provider opens in the browser', (tester) async {
    final urls = <Uri>[];
    await tester.pumpWidget(MaterialApp(home: Scaffold(
      body: SafePaymentView(info: _info, openUrl: (u) async { urls.add(u); return true; }),
    )));
    // Below the escrow explainer's card, which comes first now (2026-12-06).
    await tester.ensureVisible(find.text('Kenya Escrow'));
    await tester.pump();
    await tester.tap(find.text('Kenya Escrow'));
    expect(urls, [Uri.parse('https://www.kenyaescrow.com')]);
  });

  // It used to list five providers by name "so they still show" - a list baked
  // into the app, which named a provider BROKA has since suspended and cannot
  // be corrected on a phone that does not update. Without the server the app
  // now says the list is unavailable and keeps the generic advice.
  testWidgets('without the server, the core advice shows - and no provider list, which could be stale', (tester) async {
    await tester.pumpWidget(const MaterialApp(home: Scaffold(body: SafePaymentView(info: null))));
    expect(find.textContaining('check the item works before you pay'), findsOneWidget);
    expect(find.byKey(const Key('providers-unavailable')), findsOneWidget);
    for (final name in ['E-Confirm', 'eConfirm', 'Escrow Kenya', 'Kenya Escrow', 'Lipasafe', 'Shikilia']) {
      expect(find.text(name), findsNothing, reason: '$name must come from the server, never from the app');
    }
    expect(find.textContaining('could not be loaded'), findsOneWidget);
  });

  test('the offline fallback carries no providers, and the notice is the required wording', () {
    expect(SafePaymentInfo.offline.providers, isEmpty);
    expect(SafePaymentInfo.offline.disclaimer, startsWith('Broka does not operate these escrow services'));
    expect(SafePaymentInfo.offline.disclaimer, contains('does not hold, receive or release your money'));
    expect(SafePaymentInfo.offline.disclaimer, contains('does not guarantee their performance'));
  });

  Future<void> scrollTo(WidgetTester tester, Finder f) =>
      tester.scrollUntilVisible(f, 300, scrollable: find.byType(Scrollable).first);

  testWidgets('How BROKA works explains paying with escrow, not BROKA escrow, while payments are off', (tester) async {
    await tester.pumpWidget(MaterialApp(home: HowBrokaWorksScreen(repository: _FakeSafePayment(_info))));
    // The ambient background never settles: pump past the fetch and the fade-in.
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('Buying on BROKA'), findsOneWidget);
    await scrollTo(tester, find.text('Pay safely with escrow'));
    expect(find.text('Pay safely with escrow'), findsOneWidget);
    expect(find.byType(EscrowCallout), findsOneWidget);
    expect(find.text('Escrow: how money moves'), findsNothing);
    await scrollTo(tester, find.text('Zeno, on your side'));
    expect(find.textContaining('walks you through paying with escrow one step at a time'), findsOneWidget);
  });

  // It showed "The buyer pays BROKA... BROKA holds it" until the server
  // answered - and for good when it couldn't be reached.
  testWidgets("before the server answers - or if it can't - it never says BROKA holds the money", (tester) async {
    await tester.pumpWidget(MaterialApp(home: HowBrokaWorksScreen(repository: _FakeSafePayment(null))));
    await tester.pump(const Duration(seconds: 1));
    await scrollTo(tester, find.text('Pay safely with escrow'));
    expect(find.text('Escrow: how money moves'), findsNothing);
  });

  testWidgets('...and escrow again once payments are back', (tester) async {
    await tester.pumpWidget(MaterialApp(home: HowBrokaWorksScreen(
      repository: _FakeSafePayment(const SafePaymentInfo(
          inAppPayments: true, message: '', advice: [], providers: [], disclaimer: '')),
    )));
    await tester.pump(const Duration(seconds: 1));
    await scrollTo(tester, find.text('Escrow: how money moves'));
    expect(find.text('Escrow: how money moves'), findsOneWidget);
    expect(find.byType(EscrowCallout), findsNothing);
  });

  group('with payments hidden (the default build)', () {
    setUp(() => paymentsShown = false);
    tearDown(() => paymentsShown = true);

    testWidgets('How BROKA works says to pay directly, with nothing leading to escrow or a badge',
        (tester) async {
      await tester.pumpWidget(MaterialApp(home: HowBrokaWorksScreen(repository: _FakeSafePayment(_info))));
      await tester.pump(const Duration(seconds: 1));
      expect(find.text('Check it, then pay'), findsOneWidget);
      expect(find.byType(EscrowCallout), findsNothing);
      await scrollTo(tester, find.text('Paying safely'));
      expect(find.text('Paying safely'), findsOneWidget);
      expect(find.text('Pay safely with escrow'), findsNothing);
      await scrollTo(tester, find.text('Ranking, and what buyers see first'));
      expect(find.textContaining('Verified badge is paid for'), findsNothing);
      expect(find.textContaining('Nothing on BROKA buys a higher place'), findsOneWidget);
      expect(find.textContaining('Pay with escrow'), findsNothing);
      expect(find.text('Walk me through paying with escrow'), findsNothing);
    });
  });

  group('the escrow services screen', () {
    const full = SafePaymentInfo(
      inAppPayments: false,
      message: '',
      advice: ['Collecting in person? Meet in a busy public place.'],
      providers: [
        EscrowProvider(id: 'econfirm', name: 'E-Confirm', url: 'https://econfirm.co.ke',
            note: 'M-Pesa escrow.', tagline: 'M-Pesa escrow for most deals',
            fees: 'A commission on top, shown before you pay.', limits: 'It takes KES 100 to 500,000 a deal.',
            pay: 'an M-Pesa prompt', start: 'Tap Start Escrow.', release: 'approve with the code.',
            payout: 'E-Confirm pays you by M-Pesa.', dispute: 'The money stays held.'),
        EscrowProvider(id: 'shikilia', name: 'Shikilia', url: 'https://www.shikilia.co.ke',
            note: 'On WhatsApp.', tagline: 'Escrow on WhatsApp'),
      ],
      escrowRules: ['Never use an escrow link the other person sends you.'],
      disclaimer: "These are independent services. BROKA doesn't run them.",
    );

    testWidgets("each service: what it costs, its site, and Zeno to guide", (tester) async {
      final opened = <Uri>[];
      final asked = <String>[];
      tester.view.physicalSize = const Size(390 * 3.0, 844 * 3.0);
      tester.view.devicePixelRatio = 3.0;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(MaterialApp(home: EscrowServicesScreen(
        repository: _FakeSafePayment(full),
        openUrl: (u) async { opened.add(u); return true; },
        onZeno: asked.add,
      )));
      await tester.pump(const Duration(seconds: 1));

      expect(find.text('Pay safely with escrow'), findsOneWidget);
      // The hero's button is at the top, so it is used first, before scrolling away.
      await tester.tap(find.text('Let Zeno guide me, step by step'));
      expect(asked, [zenoEscrowPrompt]);
      // The Compare button now sits between the hero and the rules, which moved the
      // rules past what the lazy list has built; they are still on this screen.
      await scrollTo(tester, find.textContaining('Never use an escrow link'));
      expect(find.textContaining('Never use an escrow link'), findsOneWidget);

      await scrollTo(tester, find.byKey(const ValueKey('open-econfirm')));
      await tester.ensureVisible(find.byKey(const ValueKey('open-econfirm')));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.textContaining('A commission on top, shown before you pay.', findRichText: true), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('open-econfirm')));
      await tester.pump();
      expect(opened, [Uri.parse('https://econfirm.co.ke')]);
      await tester.tap(find.byKey(const ValueKey('zeno-econfirm')));
      await tester.pump();
      expect(asked.last, 'Walk me through paying with E-Confirm');
      expect(find.textContaining('independent'), findsWidgets);
    });

    // The four services as GET /pricing/safe-payment sends them (legacy_view in
    // escrow_directory/projection.py, from the catalogue's seed): its note is the
    // tagline again, plus any "Not the same company" line; its "best for" is the
    // limits again, or "See the provider's site". The card showed each field, so
    // "M-Pesa escrow on WhatsApp" was on Shikilia's card twice, and "KSh 50 to
    // KSh 240,000 (the amount the seller receives)" twice on Kenya Escrow's.
    const live = SafePaymentInfo(
      inAppPayments: false,
      message: '',
      advice: [
        "Can't see the item before you pay? Use an escrow service: it holds your money until you confirm you got what you paid for.",
        "Land: do an official search on Ardhisasa or eCitizen before you pay anything, check the seller's ID matches the title, and pay through an advocate or a bank. Never pay a broker in cash.",
        "Never send a deposit to 'hold' an item, whatever the reason given.",
      ],
      escrowRules: [
        "Open the escrow service yourself from BROKA's list. Never use an escrow link, paybill or 'agent' the other person sends you - fake escrow sites are a common scam, and they look real.",
        'Buyers: pay the escrow service, never the seller. The M-Pesa prompt or paybill should name the service, not a person.',
      ],
      providers: [
        EscrowProvider(id: 'econfirm', name: 'eConfirm', url: 'https://econfirm.co.ke/',
            note: 'M-Pesa escrow · commission plus payout reserve',
            tagline: 'M-Pesa escrow · commission plus payout reserve',
            bestFor: 'KSh 100 to KSh 500,000 (the transaction value)', pay: 'M-Pesa STK Push',
            fees: 'Platform commission 1% (published). The M-Pesa payout reserve is charged separately.',
            limits: 'KSh 100 to KSh 500,000 (the transaction value)',
            start: "Follow econfirm.co.ke's own instructions.",
            release: 'econfirm.co.ke has its own release step: check how it works on its site.',
            payout: "according to econfirm.co.ke's own rules.",
            dispute: 'Its terms describe escrow, transaction disputes and complaint handling.'),
        EscrowProvider(id: 'kenyaescrow', name: 'Kenya Escrow', url: 'https://kenyaescrow.com/',
            note: 'M-Pesa escrow · no account needed · fee bands published Not the same company as Escrow Kenya (escrowkenya.com).',
            tagline: 'M-Pesa escrow · no account needed · fee bands published',
            bestFor: 'KSh 50 to KSh 240,000 (the amount the seller receives)', pay: 'M-Pesa STK Push',
            fees: 'Fee depends on the amount: a percentage plus a fixed charge, in 11 published bands. Use the calculator for your amount.',
            limits: 'KSh 50 to KSh 240,000 (the amount the seller receives)',
            start: "Follow kenyaescrow.com's own instructions.",
            release: 'Its site describes release as controlled by the buyer.',
            payout: "according to kenyaescrow.com's own rules.",
            dispute: 'Its site advertises a dispute process that is reviewed by people.'),
        EscrowProvider(id: 'lipasafe', name: 'Lipasafe', url: 'https://lipasafe.co.ke/',
            note: 'M-Pesa escrow · account and ID check required',
            tagline: 'M-Pesa escrow · account and ID check required',
            bestFor: "See the provider's site for what it handles.", pay: 'M-Pesa',
            fees: 'Check live quotation in Lipasafe before paying', limits: 'Limits not published',
            start: "Follow lipasafe.co.ke's own instructions.",
            release: 'lipasafe.co.ke has its own release step: check how it works on its site.'),
        EscrowProvider(id: 'shikilia', name: 'Shikilia', url: 'https://www.shikilia.co.ke/',
            note: 'M-Pesa escrow on WhatsApp', tagline: 'M-Pesa escrow on WhatsApp',
            bestFor: 'From KSh 10; maximum not published', pay: 'M-Pesa',
            fees: 'Fee not publicly specified – confirm before paying',
            limits: 'From KSh 10; maximum not published',
            start: "Follow shikilia.co.ke's own instructions.",
            release: 'Its website describes delivery being confirmed with a QR code.'),
      ],
      disclaimer: 'Broka does not operate these escrow services and does not hold, receive or release your money.',
    );

    Future<void> openLive(WidgetTester tester, {double width = 390}) async {
      tester.view.physicalSize = Size(width * 3.0, 844 * 3.0);
      tester.view.devicePixelRatio = 3.0;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(MaterialApp(home: EscrowServicesScreen(
        repository: _FakeSafePayment(live),
        openUrl: (_) async => true,
        onZeno: (_) {},
      )));
      await tester.pump(const Duration(seconds: 1));
    }

    Finder inCard(String id, Finder f) =>
        find.descendant(of: find.byKey(ValueKey('escrow-service-$id')), matching: f);

    testWidgets('a service says each thing once: its tagline, its limits - and no non-answer', (tester) async {
      await openLive(tester);
      for (final p in live.providers) {
        await scrollTo(tester, find.byKey(ValueKey('escrow-service-${p.id}')));
        await tester.ensureVisible(find.byKey(ValueKey('escrow-service-${p.id}')));
        await tester.pump();
        expect(inCard(p.id, find.text(p.tagline)), findsOneWidget, reason: '${p.name}: the tagline, once');
        expect(inCard(p.id, find.textContaining(p.limits)), findsOneWidget, reason: '${p.name}: the limits, once');
        expect(inCard(p.id, find.text('Best for')), findsNothing, reason: '${p.name}: the limits again, under another name');
        expect(inCard(p.id, find.text('Open site')), findsOneWidget);
      }
      expect(find.textContaining("See the provider's site for what it handles"), findsNothing);
    });

    testWidgets("what the note adds - Kenya Escrow is not Escrow Kenya - is said once, as a caution", (tester) async {
      await openLive(tester);
      await scrollTo(tester, find.byKey(const ValueKey('escrow-service-kenyaescrow')));
      final line = inCard('kenyaescrow', find.text('Not the same company as Escrow Kenya (escrowkenya.com).'));
      expect(line, findsOneWidget);
      expect(find.descendant(of: find.ancestor(of: line, matching: find.byType(Row)).first,
          matching: find.byIcon(Icons.warning_amber_rounded)), findsOneWidget);
    });

    testWidgets('no shield or tick beside a service: they read as checked by BROKA, and these are under review',
        (tester) async {
      await openLive(tester);
      await scrollTo(tester, find.byKey(const ValueKey('escrow-service-econfirm')));
      expect(inCard('econfirm', find.byIcon(Icons.verified_user_outlined)), findsNothing);
      expect(inCard('econfirm', find.byIcon(Icons.verified_rounded)), findsNothing);
      expect(inCard('econfirm', find.text('E')), findsOneWidget, reason: 'its initial');
    });

    // "Open Kenya Escrow" came out as "Open Kenya ..." in half a phone's width
    // (seen on a phone, 2026-12-06). The test font's letters are a full em wide, so
    // whether a label fits is not something a widget test can measure: what it
    // can say is that no service's name is in the button any more.
    testWidgets("the site button doesn't carry the service's name, which cut it short", (tester) async {
      await openLive(tester);
      for (final p in live.providers) {
        await scrollTo(tester, find.byKey(ValueKey('open-${p.id}')));
        final button = find.byKey(ValueKey('open-${p.id}'));
        expect(find.descendant(of: button, matching: find.text('Open site')), findsOneWidget, reason: p.name);
        expect(find.descendant(of: button, matching: find.textContaining(p.name)), findsNothing, reason: p.name);
      }
    });

    testWidgets("How a deal works opens the service's own steps, and closes again", (tester) async {
      await openLive(tester);
      await scrollTo(tester, find.byKey(const ValueKey('how-it-works-kenyaescrow')));
      await tester.ensureVisible(find.byKey(const ValueKey('how-it-works-kenyaescrow')));
      await tester.pump();
      expect(find.text('Its site describes release as controlled by the buyer.'), findsNothing);

      await tester.tap(find.byKey(const ValueKey('how-it-works-kenyaescrow')));
      await tester.pump();
      expect(find.text('RELEASING THE MONEY'), findsOneWidget);
      expect(find.text('Its site describes release as controlled by the buyer.'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('how-it-works-kenyaescrow')));
      await tester.pump();
      expect(find.text('Its site describes release as controlled by the buyer.'), findsNothing);
    });

    testWidgets('each rule and tip leads with its point in bold', (tester) async {
      await openLive(tester);
      await scrollTo(tester, find.textContaining('Buyers: pay the escrow service'));
      final rule = tester.widget<Text>(find.textContaining('Buyers: pay the escrow service'));
      final lead = (rule.textSpan! as TextSpan).children!.first as TextSpan;
      expect(lead.text, 'Buyers: pay the escrow service, never the seller. ');
      expect(lead.style!.fontWeight, FontWeight.w700);
      // Every word is still there, in order.
      expect(rule.textSpan!.toPlainText(), live.escrowRules[1]);

      await scrollTo(tester, find.textContaining('Land: do an official search'));
      final tip = tester.widget<Text>(find.textContaining('Land: do an official search'));
      expect(((tip.textSpan! as TextSpan).children!.first as TextSpan).text, 'Land: ');
      expect(tip.textSpan!.toPlainText(), live.advice[1]);
    });

    testWidgets("the notice is in the Independent services box, the screen's last word", (tester) async {
      await openLive(tester);
      await scrollTo(tester, find.byKey(const Key('disclosure-box')));
      expect(find.descendant(of: find.byKey(const Key('disclosure-box')),
          matching: find.textContaining('Broka does not operate these escrow services')), findsOneWidget);
    });

    test('a rule is split after its first sentence, a tip also after a short label - or not at all', () {
      expect(leadOf('Open it yourself. Never use a link.'), ('Open it yourself.', 'Never use a link.'));
      expect(leadOf('Collecting in person? Meet in a busy place.'), ('Collecting in person?', 'Meet in a busy place.'));
      // A label only where asked for, and only a short one.
      expect(leadOf('Car: do an NTSA search. Then pay.'), ('Car: do an NTSA search.', 'Then pay.'));
      expect(leadOf('Car: do an NTSA search. Then pay.', labels: true), ('Car:', 'do an NTSA search. Then pay.'));
      expect(leadOf('Keep the conversation and the M-Pesa message: you will need them.', labels: true),
          ('', 'Keep the conversation and the M-Pesa message: you will need them.'));
      // One sentence is all lead or none: it is shown whole.
      expect(leadOf("Never send a deposit to 'hold' an item."), ('', "Never send a deposit to 'hold' an item."));
      expect(leadOf('M-Pesa tops out at KES 250,000, so use a bank.'), ('', 'M-Pesa tops out at KES 250,000, so use a bank.'));
    });

    testWidgets('offline, it says the list is unavailable instead of showing a stale one', (tester) async {
      await tester.pumpWidget(MaterialApp(home: EscrowServicesScreen(repository: _FakeSafePayment(null))));
      await tester.pump(const Duration(seconds: 1));
      await scrollTo(tester, find.byKey(const Key('providers-unavailable')));
      expect(find.byKey(const Key('providers-unavailable')), findsOneWidget);
      expect(find.text('Lipasafe'), findsNothing);
      expect(find.text('Escrow Kenya'), findsNothing);
    });

    testWidgets('it leads to the comparison of fees, limits and protection', (tester) async {
      await tester.pumpWidget(MaterialApp(home: EscrowServicesScreen(repository: _FakeSafePayment(full))));
      await tester.pump(const Duration(seconds: 1));
      // Under the explainer and the hero (on this 800x600 test view the card is
      // as wide as the window, so the button starts below what is built).
      await scrollTo(tester, find.byKey(const Key('open-comparison')));
      expect(find.byKey(const Key('open-comparison')), findsOneWidget);
      expect(find.text('Compare fees, limits and protection'), findsOneWidget);
    });
  });

  testWidgets('the escrow callout opens the services, and Ask Zeno the walkthrough', (tester) async {
    var opened = 0, zeno = 0;
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: Column(children: [
      EscrowCallout(onOpen: () => opened++, onZeno: () => zeno++),
      EscrowCallout(compact: true, onOpen: () => opened++, onZeno: () => zeno++),
    ]))));
    await tester.pumpAndSettle(); // the shine runs once, then stops
    expect(find.text('Pay with escrow'), findsNWidgets(2));
    await tester.tap(find.text('See escrow services  ›'));
    await tester.tap(find.text('Ask Zeno').last);
    expect((opened, zeno), (1, 1));
  });

  group("an auction winner's Pay now", () {
    // A won auction, as GET /auctions/{id} returns it to its winner.
    setUp(() {
      ApiService.currentUserId = 'buyer-1';
      setFakeRoute((uri) => switch (uri.path) {
            '/auctions/a1' => {
                'id': 'a1', 'name': 'iPhone 13', 'status': 'ended', 'bid_count': 4,
                'outcome': 'won', 'winner_id': 'buyer-1', 'winning_amount': 85000,
                'deal_id': 'deal-1',
              },
            '/auction/a1/leaderboard' => <Object?>[],
            _ => null,
          });
    });
    tearDown(() {
      ApiService.currentUserId = null;
      setFakeRoute(null);
    });

    Future<void> payNow(WidgetTester tester, SafePaymentRepository payments) async {
      await tester.pumpWidget(MaterialApp(
          home: AuctionScreen(listingId: 'a1', safePayment: payments)));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      await tester.tap(find.text('Pay now'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
    }

    // It went straight to a form saying "your payment is held in escrow" -
    // a promise BROKA can't keep while it holds no payments, made just
    // before the server refused the payment.
    testWidgets('opens the advice, not an escrow form, while payments are off', (tester) async {
      await payNow(tester, _FakeSafePayment(_info));
      expect(find.text('Pay safely with escrow'), findsOneWidget);
      expect(find.text('Pay for your win'), findsNothing);
      expect(find.textContaining('held in escrow'), findsNothing);
    });

    testWidgets('...and the escrow payment once payments are back', (tester) async {
      await payNow(tester, _FakeSafePayment(const SafePaymentInfo(
          inAppPayments: true, message: '', advice: [], providers: [], disclaimer: '')));
      expect(find.text('Pay for your win'), findsOneWidget);
      expect(find.text('Pay safely with escrow'), findsNothing);
    });
  });
}
