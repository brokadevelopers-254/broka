// Transaction preparation (lib/features/safe_payment/): before an escrow
// provider's website opens, the person can prepare the other party's name,
// phone and email.
//
// What must hold, and is tested here:
//   * each provider's own requirements decide what is Required, Optional, Not
//     needed or Not documented - and Not documented is never shown as anything
//     softer;
//   * phone and email are validated whether or not they are required;
//   * the details can be typed, picked from contacts (one value, no permission),
//     or asked for through the share sheet, which sends nothing by itself;
//   * they can be copied whole or field by field;
//   * EVERY way of opening a provider enters this step, and the provider opens
//     only on "Continue to provider" and only on its own domain;
//   * Zeno's link opens the right provider for the right side, or opens nothing;
//   * none of what is typed goes to BROKA's servers, to a log, or to disk.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:broka/core/utils/result.dart';
import 'package:broka/features/safe_payment/contact_picker.dart';
import 'package:broka/features/safe_payment/counterparty_details.dart';
import 'package:broka/features/safe_payment/provider_directory.dart';
import 'package:broka/features/safe_payment/provider_directory_repository.dart';
import 'package:broka/features/safe_payment/transaction_preparation.dart';
import 'package:broka/features/safe_payment/transaction_preparation_screen.dart';
import 'package:broka/features/stores/presentation/command_center/command_center.dart';
import 'package:broka/features/zeno_assistant/domain/zeno_action.dart';
import 'package:broka/features/stores/data/creative_share.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_api.dart';
import 'support/preparation_harness.dart';

Map<String, dynamic> _fixture(String name) =>
    jsonDecode(File('test/fixtures/$name').readAsStringSync()) as Map<String, dynamic>;

final _fetched = DateTime.utc(2026, 11, 16, 9);

ProviderDirectory _directory() => ProviderDirectory.tryParse(_fixture('directory_plain.json'), fetchedAt: _fetched)!;

ProviderTarget _target(String id) => ProviderTarget.fromListing(_directory().byId(id)!);

// ── Fakes ───────────────────────────────────────────────────────────────────

class _Picker implements ContactPicker {
  _Picker({this.contact, this.error});
  final PickedContact? contact;
  final ContactPickerProblem? error;
  final List<ContactField> asked = [];

  @override
  Future<PickedContact?> pick(ContactField field) async {
    asked.add(field);
    if (error != null) throw ContactPickerException(error!);
    return contact;
  }
}

class _Share implements CreativeShare {
  _Share([this.outcome = CreativeShareOutcome.shared]);
  final CreativeShareOutcome outcome;
  final List<String> texts = [];

  @override
  Future<CreativeShareOutcome> text(String text, {Rect? origin}) async {
    texts.add(text);
    return outcome;
  }

  @override
  Future<CreativeShareOutcome> image(String url, {required String caption, String? fileName, Rect? origin}) =>
      throw UnimplementedError('the preparation step shares text only');
}

class _Phone {
  final opened = <Uri>[];
  final copied = <String>[];
  final shared = _Share();
  late final PreparationServices services = PreparationServices(
    openUrl: (u) async {
      opened.add(u);
      return true;
    },
    copy: (t) async => copied.add(t),
    share: shared,
  );
}

Future<_Phone> _open(
  WidgetTester tester,
  String provider, {
  TransactionRole? role,
  ContactPicker? picker,
  CreativeShare? share,
  _Phone? phone,
  ProviderTarget? target,
}) async {
  usePhoneView(tester);
  final p = phone ?? _Phone();
  // Opening is always a NEW route in the app. Pumping a second screen of the same
  // type straight over the first would reuse its State (its typed text, its
  // Review step), which no person can ever do - so start from nothing.
  await tester.pumpWidget(const MaterialApp(home: SizedBox()));
  await tester.pumpWidget(MaterialApp(
    home: TransactionPreparationScreen(
      target: target ?? _target(provider),
      initialRole: role,
      animateBackground: false,
      services: PreparationServices(
        openUrl: p.services.openUrl,
        copy: p.services.copy,
        share: share ?? p.shared,
        contactPicker: picker,
      ),
    ),
  ));
  await settle(tester);
  return p;
}

void main() {
  setUpAll(installFakeApi);
  setUp(clearFakeRequests);

  // ═══ The rules, without a screen ═══════════════════════════════════════════

  group('what a provider needs, as the server describes it', () {
    test('each of the four words is read, and anything else is "not documented"', () {
      expect(FieldRequirement.fromWire('required'), FieldRequirement.required);
      expect(FieldRequirement.fromWire('optional'), FieldRequirement.optional);
      expect(FieldRequirement.fromWire('not_required'), FieldRequirement.notRequired);
      expect(FieldRequirement.fromWire('unknown'), FieldRequirement.unknown);
      for (final odd in <Object?>['mandatory', 'Required', '', null, 5, true, <Object?>[]]) {
        expect(FieldRequirement.fromWire(odd), FieldRequirement.unknown, reason: '$odd');
      }
      expect(FieldRequirement.unknown.label, 'Not documented');
      expect(FieldRequirement.notRequired.label, 'Not needed');
    });

    test('a missing or malformed section is "not documented" everywhere, never softer', () {
      for (final bad in <Object?>[null, 5, 'x', <Object?>[], {}, {'counterparty_fields': 'nope'}]) {
        final r = SetupRequirements.fromJson(bad);
        expect([r.fullName, r.phone, r.email], everyElement(FieldRequirement.unknown), reason: '$bad');
        expect(r.buyerNeedsAccount, isNull);
        expect(r.sellerNeedsAccount, isNull);
        expect(r.verifiedByBroka, isFalse);
      }
    });

    test('every listed provider carries its own requirements from the server', () {
      final dir = _directory();
      SetupRequirements of(String id) => dir.byId(id)!.setup;
      expect([of('kenyaescrow').fullName, of('kenyaescrow').phone, of('kenyaescrow').email],
          [FieldRequirement.notRequired, FieldRequirement.required, FieldRequirement.notRequired]);
      expect([of('kelele').fullName, of('kelele').phone, of('kelele').email], everyElement(FieldRequirement.optional));
      expect([of('aminitrust').fullName, of('aminitrust').phone, of('aminitrust').email],
          [FieldRequirement.unknown, FieldRequirement.optional, FieldRequirement.optional]);
      expect([of('tumalock').fullName, of('tumalock').phone, of('tumalock').email], everyElement(FieldRequirement.required));
      // Nothing starts out verified by BROKA.
      for (final p in dir.providers) {
        expect(p.setup.verifiedByBroka, isFalse, reason: p.id);
      }
    });

    test('accounts are described as documented, and a gap is said to be a gap', () {
      final dir = _directory();
      String line(String id) => dir.byId(id)!.setup.registrationSummary(registrationRequired: dir.byId(id)!.registrationRequired);
      expect(line('kenyaescrow'), 'No account needed');
      expect(line('aminitrust'), 'Account needed for both the buyer and the seller');
      expect(line('tumalock'), 'Account needed for both the buyer and the seller');
      expect(line('kelele'), "The seller doesn't need an account; whether the buyer does is not documented");
      expect(SetupRequirements.undocumented.registrationSummary(), 'Not documented');
      expect(const SetupRequirements(buyerNeedsAccount: true).registrationSummary(),
          'The buyer needs an account; whether the seller does is not documented');
    });

    test('the roles read from the wire, and the other party is the other side', () {
      expect(TransactionRole.fromWire('buying'), TransactionRole.buying);
      expect(TransactionRole.fromWire('selling'), TransactionRole.selling);
      for (final odd in <Object?>['Buying', 'buyer', '', null, 1]) {
        expect(TransactionRole.fromWire(odd), isNull, reason: '$odd');
      }
      expect(TransactionRole.buying.otherParty, 'seller');
      expect(TransactionRole.selling.otherParty, 'buyer');
    });
  });

  group('phone numbers', () {
    String? e164(String raw, {PhoneCountry country = kDefaultPhoneCountry}) =>
        parsePhone(raw, country: country).phone?.e164;

    test('every way a Kenyan number is written means the same number, with +254 as the default', () {
      for (final raw in [
        '0712345678', '0712 345 678', '712345678', '254712345678', '+254712345678', '+254 712 345 678',
        '00254712345678', '(0712) 345-678', '+254 0712 345 678', '0712.345.678',
      ]) {
        expect(e164(raw), '+254712345678', reason: raw);
      }
      expect(e164('0112345678'), '+254112345678', reason: 'the 01.. range is mobile too');
      final p = parsePhone('0712 345 678').phone!;
      expect((p.display, p.copy), ('+254 712 345 678', '0712345678'));
    });

    test('a number of another country keeps its own code, and copies in full', () {
      expect(e164('+256 712 345 678'), '+256712345678');
      expect(e164('0712345678', country: kPhoneCountries[1]), '+256712345678', reason: 'Uganda chosen as the code');
      expect(parsePhone('+256712345678').phone!.copy, '+256712345678');
      expect(parsePhone('+255712345678').phone!.display, '+255 712 345 678');
      expect(e164('+44 7911 123456'), '+447911123456', reason: 'a country the screen does not list: length checked only');
    });

    test('a wrong number is refused with a reason', () {
      expect(parsePhone('071234567').problem, contains('too short'));
      expect(parsePhone('07123456789').problem, contains('too long'));
      expect(parsePhone('0312345678').problem, 'A Kenyan mobile number starts with 07 or 01.');
      expect(parsePhone('abc').problem, contains('digits only'));
      expect(parsePhone('0712-345-67x').problem, contains('digits only'));
      expect(parsePhone('+12').problem, contains('does not look right'));
      expect(parsePhone('<script>').problem, isNotNull);
      for (final bad in ['0712', '+254', '+', '++254712345678']) {
        expect(parsePhone(bad).phone, isNull, reason: bad);
      }
    });

    test('an empty field is not an error here: whether it matters is the provider\u2019s call', () {
      final r = parsePhone('   ');
      expect((r.phone, r.problem), (null, null));
    });
  });

  group('email and name', () {
    test('emails: well formed or refused, empty is left to the provider', () {
      for (final ok in ['jane@example.com', 'jane.w+escrow@mail.co.ke', ' a_b@c-d.org ']) {
        expect(emailProblem(ok), isNull, reason: ok);
      }
      for (final bad in ['jane', 'jane@', '@example.com', 'jane@example', 'jane@@example.com', 'ja ne@example.com',
        'jane@example..com', 'jane@exa mple.com', 'jane@.com', '${'x' * 300}@example.com']) {
        expect(emailProblem(bad), 'Enter a valid email address, like name@example.com.', reason: bad);
      }
      expect(emailProblem(''), isNull);
    });

    test('names: tidied, with letters, not an email or a number', () {
      expect(tidyName('  Jane \t  Wanjiku\n'), 'Jane Wanjiku');
      expect(nameProblem('Jane Wanjiku'), isNull);
      expect(nameProblem('Wanjiru'), isNull, reason: 'one name is allowed');
      expect(nameProblem('Åsa Müller-Ouma'), isNull, reason: 'letters of any script');
      expect(nameProblem('J'), isNotNull);
      expect(nameProblem('12345'), isNotNull);
      expect(nameProblem('jane@example.com'), isNotNull);
      expect(nameProblem('x' * 81), 'That name is too long.');
      expect(nameProblem(''), isNull);
    });
  });

  group('checking the details against what the provider needs', () {
    DetailsCheck check(String id, {String name = '', String phone = '', String email = ''}) =>
        checkDetails(fullName: name, phone: phone, email: email, requirements: _directory().byId(id)!.setup);

    test('Kenya Escrow needs only the phone: it can go ahead with nothing else', () {
      final c = check('kenyaescrow', phone: '0712 345 678');
      expect(c.ok, isTrue);
      expect(c.details.phone!.e164, '+254712345678');
      expect(check('kenyaescrow').problems.keys, [CounterpartyField.phone]);
    });

    test('TumaLock needs all three, each named when missing', () {
      final c = check('tumalock');
      expect(c.problems.keys.toSet(), CounterpartyField.values.toSet());
      expect(c.problems[CounterpartyField.email], 'Required: this provider needs the email address.');
      expect(check('tumalock', name: 'Jane Wanjiku', phone: '0712345678', email: 'jane@example.com').ok, isTrue);
    });

    test('email: required where the provider says so, optional or left alone where it does not', () {
      expect(check('tumalock', name: 'Jane W', phone: '0712345678').problems.keys, [CounterpartyField.email]);
      for (final id in ['kenyaescrow', 'kelele', 'aminitrust']) {
        expect(check(id, name: 'Jane W', phone: '0712345678').problems.containsKey(CounterpartyField.email), isFalse,
            reason: '$id does not require an email');
      }
    });

    test('Not documented is not "required" and not "optional": nothing is forced, and nothing is claimed', () {
      final c = check('aminitrust');                                     // its full name is "unknown"
      expect(c.ok, isTrue, reason: 'nothing at AminiTrust is required, so an empty form can go ahead');
      expect(_directory().byId('aminitrust')!.setup.fullName.label, 'Not documented');
    });

    test('whatever is typed must be well formed, even where it is not required', () {
      final c = check('kelele', name: 'Jane Wanjiku', phone: '12345', email: 'not-an-email');
      expect(c.problems[CounterpartyField.phone], isNotNull);
      expect(c.problems[CounterpartyField.email], 'Enter a valid email address, like name@example.com.');
      expect(c.ok, isFalse);
      expect(checkDetails(fullName: '', phone: '', email: 'x', requirements: SetupRequirements.undocumented).ok, isFalse);
    });

    test('a bad value is not carried into the prepared details', () {
      final c = check('kelele', name: 'Jane Wanjiku', phone: '0712345678', email: 'bad');
      expect(c.details.email, '');
      expect(c.details.fullName, 'Jane Wanjiku');
    });

    test('a different country code on the field completes a number typed without one', () {
      final c = checkDetails(fullName: '', phone: '0712345678', email: '',
          requirements: SetupRequirements.undocumented, country: kPhoneCountries[2]);
      expect(c.details.phone!.e164, '+255712345678');
    });
  });

  group('what is said to the other person, and what is copied', () {
    String message(String id) =>
        requestMessage(providerName: _directory().byId(id)!.name, requirements: _directory().byId(id)!.setup);

    test('it always asks for a name and a phone, and for an email only where the provider requires one', () {
      for (final id in ['kenyaescrow', 'kelele', 'aminitrust']) {
        expect(message(id), allOf(contains('Your full name'), contains('Your phone number'), isNot(contains('email'))), reason: id);
      }
      expect(message('tumalock'), allOf(contains('Your full name'), contains('Your phone number'), contains('Your email address')));
    });

    test('it names the provider, carries no link and no private detail, and says never to send a PIN or OTP', () {
      for (final id in ['kenyaescrow', 'kelele', 'aminitrust', 'tumalock']) {
        final m = message(id);
        expect(m, contains(_directory().byId(id)!.name));
        expect(m, isNot(contains('http')));
        expect(m, isNot(matches(RegExp(r'[0-9]{6,}'))), reason: 'no number of any kind');
        expect(m, contains("Please don't send any PIN, OTP, password or payment link."));
      }
    });

    test('"copy all" is the entered details, labelled - and only those', () {
      final c = checkDetails(fullName: 'Jane  Wanjiku', phone: '0712 345 678', email: ' jane@example.com ',
          requirements: SetupRequirements.undocumented);
      expect(c.details.copyAll, 'Full name: Jane Wanjiku\nPhone: 0712345678\nEmail: jane@example.com');
      expect(checkDetails(fullName: '', phone: '0712345678', email: '', requirements: SetupRequirements.undocumented)
          .details.copyAll, 'Phone: 0712345678');
      expect(PreparedDetails.empty.copyAll, isEmpty);
      expect(PreparedDetails.empty.isEmpty, isTrue);
    });
  });

  // ═══ The screen ════════════════════════════════════════════════════════════

  group('the provider panel shows each provider\u2019s own facts', () {
    testWidgets('name, official website, review status and the account line', (tester) async {
      await _open(tester, 'tumalock');
      expect(find.byKey(const Key('prep-provider-name')), findsOneWidget);
      expect(find.text('TumaLock'), findsWidgets);
      expect(find.byKey(const Key('prep-provider-site')), findsOneWidget);
      expect(tester.widget<Text>(find.byKey(const Key('prep-provider-site'))).data, 'tumalock.com');
      expect(tester.widget<Text>(find.byKey(const Key('prep-review-label'))).data, 'Under review: not yet verified by Broka');
      expect(tester.widget<Text>(find.byKey(const Key('prep-registration'))).data,
          'Account needed for both the buyer and the seller');
    });

    testWidgets('Kenya Escrow says no account, and warns it is not Escrow Kenya', (tester) async {
      await _open(tester, 'kenyaescrow');
      expect(tester.widget<Text>(find.byKey(const Key('prep-registration'))).data, 'No account needed');
      expect(find.text('Not the same company as Escrow Kenya (escrowkenya.com).'), findsOneWidget);
    });

    testWidgets('Kelele says what is and is not documented about accounts', (tester) async {
      await _open(tester, 'kelele');
      expect(tester.widget<Text>(find.byKey(const Key('prep-registration'))).data,
          "The seller doesn't need an account; whether the buyer does is not documented");
    });

    testWidgets("the provider's own notes are shown as good to know", (tester) async {
      await _open(tester, 'tumalock');
      await reveal(tester, find.byKey(const Key('prep-notes')));
      expect(find.textContaining('real full name, a Kenyan mobile number and an email address'), findsOneWidget);
      expect(find.textContaining('has not tested whether a whole transaction can be completed in a mobile browser'), findsOneWidget);
      expect(find.textContaining('app-free', findRichText: true), findsNothing);
    });

    testWidgets('it says BROKA has not verified the requirements, and never that it has', (tester) async {
      await _open(tester, 'kenyaescrow');
      expect(find.textContaining("BROKA hasn't verified this yet"), findsOneWidget);
      final text = allText(tester).toLowerCase();
      for (final banned in ['guaranteed', 'fully safe', 'broka-approved', 'broka approved', 'verified by broka.']) {
        expect(text.contains(banned), isFalse, reason: banned);
      }
    });

    testWidgets('a verified review is stated as BROKA having checked it, and only then', (tester) async {
      final t = _target('kenyaescrow');
      final verified = ProviderTarget(
        id: t.id, name: t.name, domain: t.domain, websiteUrl: t.websiteUrl,
        requirements: const SetupRequirements(phone: FieldRequirement.required, verifiedByBroka: true),
      );
      await _open(tester, 'kenyaescrow', target: verified);
      expect(find.textContaining('as BROKA has checked it'), findsOneWidget);
      expect(find.textContaining("hasn't verified"), findsNothing);
    });

    testWidgets('the required independent-services notice is always on the screen', (tester) async {
      await _open(tester, 'kelele');
      await reveal(tester, find.byKey(const Key('disclosure-box')));
      expect(find.textContaining('Broka does not operate these escrow services'), findsOneWidget);
    });
  });

  group('Required, Optional, Not needed and Not documented, per provider', () {
    Future<Map<String, String>> badges(WidgetTester tester, String id) async {
      await _open(tester, id);
      final out = <String, String>{};
      for (final k in ['name', 'phone', 'email']) {
        final f = find.byKey(Key('prep-req-$k'));
        await reveal(tester, f);
        out[k] = tester.widget<CcBadge>(f).label;
      }
      return out;
    }

    testWidgets('Kenya Escrow: only the phone is required', (tester) async {
      expect(await badges(tester, 'kenyaescrow'), {'name': 'Not needed', 'phone': 'Required', 'email': 'Not needed'});
    });

    testWidgets('Kelele: nothing is required, all three are optional', (tester) async {
      expect(await badges(tester, 'kelele'), {'name': 'Optional', 'phone': 'Optional', 'email': 'Optional'});
    });

    testWidgets('AminiTrust: its full name is Not documented - not Optional', (tester) async {
      expect(await badges(tester, 'aminitrust'), {'name': 'Not documented', 'phone': 'Optional', 'email': 'Optional'});
    });

    testWidgets('TumaLock: all three are required', (tester) async {
      expect(await badges(tester, 'tumalock'), {'name': 'Required', 'phone': 'Required', 'email': 'Required'});
    });
  });

  group('your side of the deal', () {
    testWidgets('buying: the other person is the seller', (tester) async {
      await _open(tester, 'kenyaescrow');
      expect(find.textContaining("Say whether you're buying or selling"), findsOneWidget);
      await tapVisible(tester, find.byKey(const Key('prep-role-buying')));
      expect(find.text("You'll prepare the seller's details."), findsOneWidget);
      expect(find.text("The seller's details"), findsOneWidget);
    });

    testWidgets('selling: the other person is the buyer, and the choice can be changed', (tester) async {
      await _open(tester, 'kenyaescrow');
      await tapVisible(tester, find.byKey(const Key('prep-role-selling')));
      expect(find.text("You'll prepare the buyer's details."), findsOneWidget);
      await tapVisible(tester, find.byKey(const Key('prep-role-buying')));
      expect(find.text("You'll prepare the seller's details."), findsOneWidget);
    });

    testWidgets('a side Zeno already established is preselected', (tester) async {
      await _open(tester, 'kenyaescrow', role: TransactionRole.selling);
      expect(find.text("You'll prepare the buyer's details."), findsOneWidget);
      expect(find.byKey(const Key('prep-role-problem')), findsNothing);
    });

    testWidgets('without a side the person is asked, and cannot go ahead', (tester) async {
      await _open(tester, 'kelele');
      await tapVisible(tester, find.byKey(const Key('prep-review')));
      await settle(tester);
      expect(find.byKey(const Key('prep-role-problem')), findsOneWidget);
      expect(find.text("Choose whether you're buying or selling."), findsOneWidget);
      expect(find.byKey(const Key('prep-continue')), findsNothing);
    });

    testWidgets('the question is brought into view: Review is below the form, the side is at the top', (tester) async {
      await _open(tester, 'kelele');
      await tapVisible(tester, find.byKey(const Key('prep-review')));
      await settle(tester);
      final problem = tester.getRect(find.byKey(const Key('prep-role-problem')));
      final screen = tester.getRect(find.byKey(const Key('prep-screen')));
      expect(problem.top, greaterThanOrEqualTo(screen.top));
      expect(problem.bottom, lessThanOrEqualTo(screen.bottom), reason: 'on screen, not above the fold');
    });

    testWidgets('choosing a side clears the question', (tester) async {
      await _open(tester, 'kelele');
      await tapVisible(tester, find.byKey(const Key('prep-review')));
      await settle(tester);
      await tapVisible(tester, find.byKey(const Key('prep-role-selling')));
      expect(find.byKey(const Key('prep-role-problem')), findsNothing);
    });

    testWidgets('a field that needs fixing gets the cursor, so it is on screen when the keyboard opens', (tester) async {
      await _open(tester, 'tumalock', role: TransactionRole.buying);
      await typeInto(tester, const Key('prep-name'), 'Jane Wanjiku');
      await typeInto(tester, const Key('prep-phone'), '12345');
      await tapVisible(tester, find.byKey(const Key('prep-review')));
      await settle(tester);
      expect(tester.widget<TextField>(find.byKey(const Key('prep-phone'))).focusNode!.hasFocus, isTrue,
          reason: 'the phone is the first field with a problem');
      expect(find.textContaining('too short'), findsOneWidget);
    });
  });

  group('entering the details by hand', () {
    testWidgets('typed details are checked, reviewed, and shown as they will be used', (tester) async {
      await _open(tester, 'tumalock', role: TransactionRole.buying);
      await fillAndReview(tester, role: null, name: '  Jane   Wanjiku ', phone: '0712 345 678', email: 'jane@example.com');
      expect(find.byKey(const Key('prep-summary')), findsOneWidget);
      expect(find.text('Jane Wanjiku'), findsOneWidget);
      expect(find.text('+254 712 345 678'), findsOneWidget);
      expect(find.text('jane@example.com'), findsOneWidget);
      expect(find.byKey(const Key('prep-form')), findsNothing, reason: 'the form is replaced by the summary');
    });

    testWidgets('a missing required field is named under the field and keeps the person on the form', (tester) async {
      await _open(tester, 'tumalock', role: TransactionRole.buying);
      await fillAndReview(tester, role: null, name: 'Jane Wanjiku', phone: '0712345678');   // no email
      expect(find.text('Required: this provider needs the email address.'), findsOneWidget);
      expect(find.byKey(const Key('prep-summary')), findsNothing);
      expect(find.byKey(const Key('prep-continue')), findsNothing);
    });

    testWidgets('an invalid phone number is refused with a reason, even where a phone is optional', (tester) async {
      await _open(tester, 'kelele', role: TransactionRole.selling);
      await fillAndReview(tester, role: null, phone: '12345');
      expect(find.textContaining('too short'), findsOneWidget);
      expect(find.byKey(const Key('prep-summary')), findsNothing);
      await typeInto(tester, const Key('prep-phone'), '0312345678');
      await tapVisible(tester, find.byKey(const Key('prep-review')));
      expect(find.text('A Kenyan mobile number starts with 07 or 01.'), findsOneWidget);
    });

    testWidgets('an invalid email is refused with a reason, even where an email is optional', (tester) async {
      await _open(tester, 'kelele', role: TransactionRole.selling);
      await fillAndReview(tester, role: null, phone: '0712345678', email: 'jane@@example');
      expect(find.text('Enter a valid email address, like name@example.com.'), findsOneWidget);
      expect(find.byKey(const Key('prep-summary')), findsNothing);
    });

    testWidgets('an optional email can be left empty', (tester) async {
      await _open(tester, 'kelele', role: TransactionRole.buying);
      await fillAndReview(tester, role: null, name: 'Jane Wanjiku', phone: '0712345678');
      expect(find.byKey(const Key('prep-summary')), findsOneWidget);
      expect(find.byKey(const Key('prep-copy-email')), findsNothing, reason: 'there is no email to copy');
    });

    testWidgets('"Enter manually" puts the cursor in the form', (tester) async {
      await _open(tester, 'kelele');
      await tapVisible(tester, find.byKey(const Key('prep-manual')));
      final focus = tester.widget<TextField>(find.byKey(const Key('prep-name'))).focusNode!;
      expect(focus.hasFocus, isTrue);
    });

    testWidgets('the country code defaults to Kenya\u2019s +254 and can be changed', (tester) async {
      await _open(tester, 'kelele', role: TransactionRole.buying);
      expect(find.text('+254'), findsOneWidget);
      await tapVisible(tester, find.byKey(const Key('prep-phone-country')));
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.text('Uganda +256').last);
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('+256'), findsOneWidget);
      await fillAndReview(tester, role: null, phone: '0712345678');
      expect(find.text('+256 712 345 678'), findsOneWidget);
    });

    testWidgets('the fields do not offer to autofill, suggest or learn another person\u2019s details', (tester) async {
      await _open(tester, 'tumalock');
      for (final key in ['prep-name', 'prep-phone', 'prep-email']) {
        final f = tester.widget<TextField>(find.byKey(Key(key)));
        expect(f.autocorrect, isFalse, reason: key);
        expect(f.enableSuggestions, isFalse, reason: key);
        expect(f.autofillHints, isNull, reason: key);
      }
    });

    testWidgets('editing from the summary goes back to the form with everything still typed', (tester) async {
      await _open(tester, 'kelele', role: TransactionRole.buying);
      await fillAndReview(tester, role: null, name: 'Jane Wanjiku', phone: '0712345678');
      await tapVisible(tester, find.byKey(const Key('prep-edit')));
      expect(find.byKey(const Key('prep-form')), findsOneWidget);
      expect(tester.widget<TextField>(find.byKey(const Key('prep-name'))).controller!.text, 'Jane Wanjiku');
      expect(tester.widget<TextField>(find.byKey(const Key('prep-phone'))).controller!.text, '0712345678');
    });
  });

  group('selecting a contact', () {
    testWidgets('one phone number and its name fill the form', (tester) async {
      final picker = _Picker(contact: const PickedContact(value: '+254 722 000 111', name: 'Jane Wanjiku'));
      await _open(tester, 'kelele', picker: picker);
      await tapVisible(tester, find.byKey(const Key('prep-pick-contact')));
      expect(picker.asked, [ContactField.phone]);
      expect(tester.widget<TextField>(find.byKey(const Key('prep-name'))).controller!.text, 'Jane Wanjiku');
      expect(tester.widget<TextField>(find.byKey(const Key('prep-phone'))).controller!.text, '+254 722 000 111');
      await fillAndReview(tester, role: TransactionRole.buying);
      expect(find.text('+254 722 000 111'), findsOneWidget);
    });

    testWidgets('a name already typed is not overwritten by the contact\u2019s', (tester) async {
      await _open(tester, 'kelele', picker: _Picker(contact: const PickedContact(value: '0722000111', name: 'Someone Else')));
      await typeInto(tester, const Key('prep-name'), 'Jane Wanjiku');
      await tapVisible(tester, find.byKey(const Key('prep-pick-contact')));
      expect(tester.widget<TextField>(find.byKey(const Key('prep-name'))).controller!.text, 'Jane Wanjiku');
      expect(tester.widget<TextField>(find.byKey(const Key('prep-phone'))).controller!.text, '0722000111');
    });

    testWidgets('an email can be picked on its own, and asks for the email field', (tester) async {
      final picker = _Picker(contact: const PickedContact(value: 'jane@example.com', name: 'Jane Wanjiku'));
      await _open(tester, 'tumalock', picker: picker);
      await tapVisible(tester, find.byKey(const Key('prep-pick-email')));
      expect(picker.asked, [ContactField.email]);
      expect(tester.widget<TextField>(find.byKey(const Key('prep-email'))).controller!.text, 'jane@example.com');
    });

    testWidgets('closing the picker without choosing changes nothing and says nothing', (tester) async {
      final picker = _Picker();                                              // contact: null
      await _open(tester, 'kelele', picker: picker);
      await typeInto(tester, const Key('prep-phone'), '0712345678');
      await tapVisible(tester, find.byKey(const Key('prep-pick-contact')));
      expect(picker.asked, [ContactField.phone]);
      expect(tester.widget<TextField>(find.byKey(const Key('prep-phone'))).controller!.text, '0712345678');
      expect(find.byKey(const Key('prep-contact-message')), findsNothing);
    });

    for (final (problem, words) in [
      (ContactPickerProblem.denied, "Your contacts couldn't be opened."),
      (ContactPickerProblem.unavailable, "This phone can't open your contacts from here."),
      (ContactPickerProblem.failed, "That contact couldn't be read."),
    ]) {
      testWidgets('${problem.name}: it says so, and typing and requesting still work', (tester) async {
        final phone = await _open(tester, 'kelele', picker: _Picker(error: problem));
        await tapVisible(tester, find.byKey(const Key('prep-pick-contact')));
        expect(find.byKey(const Key('prep-contact-message')), findsOneWidget);
        expect(find.textContaining(words), findsOneWidget);
        // Everything else is untouched.
        await fillAndReview(tester, role: TransactionRole.buying, phone: '0712345678');
        expect(find.byKey(const Key('prep-summary')), findsOneWidget);
        await tapVisible(tester, find.byKey(const Key('prep-continue')));
        expect(phone.opened, [Uri.parse('https://kelele.co.ke/escrow.html')]);
      });
    }

    test('the platform picker turns every channel answer into a pick, a cancel or a reason', () async {
      const channel = MethodChannel(PlatformContactPicker.channelName);
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      Future<Object?> run(Future<Object?> Function(MethodCall) handler, ContactField field) async {
        messenger.setMockMethodCallHandler(channel, handler);
        addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
        try {
          return await const PlatformContactPicker().pick(field);
        } on ContactPickerException catch (e) {
          return e.problem;
        }
      }

      final picked = await run((c) async => {'value': ' +254722000111 ', 'name': ' Jane '}, ContactField.phone) as PickedContact;
      expect((picked.value, picked.name), ('+254722000111', 'Jane'));
      expect(await run((c) async => null, ContactField.phone), isNull, reason: 'closed');
      expect(await run((c) async => {'value': '  '}, ContactField.phone), isNull, reason: 'nothing usable');
      expect(await run((c) async => 'junk', ContactField.phone), isNull);
      expect(await run((c) async => throw PlatformException(code: 'permission_denied'), ContactField.phone),
          ContactPickerProblem.denied);
      expect(await run((c) async => throw PlatformException(code: 'unavailable'), ContactField.email),
          ContactPickerProblem.unavailable);
      expect(await run((c) async => throw PlatformException(code: 'boom'), ContactField.phone), ContactPickerProblem.failed);
      var sent = <String, dynamic>{};
      await run((c) async {
        sent = Map<String, dynamic>.from(c.arguments as Map);
        return null;
      }, ContactField.email);
      expect(sent, {'field': 'email'}, reason: 'it names the one field it wants, nothing else');
      messenger.setMockMethodCallHandler(channel, null);
      expect(await run((c) async => throw MissingPluginException(), ContactField.phone), ContactPickerProblem.unavailable,
          reason: 'a platform with no picker (the web, a test)');
    });

    test('no contacts permission is declared or requested anywhere in the app', () {
      final manifest = File('android/app/src/main/AndroidManifest.xml').readAsStringSync();
      expect(manifest.contains('READ_CONTACTS'), isFalse);
      expect(manifest.contains('WRITE_CONTACTS'), isFalse);
      final podfile = File('ios/Podfile').readAsStringSync();
      expect(podfile, contains("'PERMISSION_CONTACTS=0'"));
      expect(File('ios/Runner/Info.plist').readAsStringSync().contains('NSContactsUsageDescription'), isFalse);
      // Nor does the Dart side ask: the picker imports no permission plugin (its comments may say so).
      final imports = File('lib/features/safe_payment/contact_picker.dart').readAsLinesSync().where((l) => l.startsWith('import '));
      expect(imports.any((l) => l.contains('permission_handler') || l.contains('contacts')), isFalse);
      expect(File('android/app/src/main/kotlin/com/broka/app/ContactPicker.kt').readAsStringSync(),
          allOf(contains('ACTION_PICK'), contains('Phone.CONTENT_URI'), isNot(contains('requestPermissions'))));
    });
  });

  group('requesting the details', () {
    testWidgets('opens the share sheet with the message and sends nothing by itself', (tester) async {
      final share = _Share();
      await _open(tester, 'tumalock', share: share);
      await tapVisible(tester, find.byKey(const Key('prep-request')));
      expect(share.texts, hasLength(1));
      expect(share.texts.single, requestMessage(providerName: 'TumaLock', requirements: _target('tumalock').requirements));
      expect(share.texts.single, contains('Your email address'));
      expect(share.texts.single, isNot(contains('http')));
      // The sheet was opened and that is all: the screen has moved nowhere and opened nothing.
      expect(find.byType(TransactionPreparationScreen), findsOneWidget);
    });

    testWidgets('an email is not asked for where the provider does not require it', (tester) async {
      final share = _Share();
      await _open(tester, 'kenyaescrow', share: share);
      await tapVisible(tester, find.byKey(const Key('prep-request')));
      expect(share.texts.single, allOf(contains('Your phone number'), isNot(contains('email'))));
    });

    testWidgets('a share sheet that will not open says so and points to Copy', (tester) async {
      await _open(tester, 'kelele', share: _Share(CreativeShareOutcome.failed));
      await tapVisible(tester, find.byKey(const Key('prep-request')));
      expect(find.textContaining("The share sheet couldn't open"), findsOneWidget);
    });

    testWidgets('dismissing the share sheet is not an error', (tester) async {
      await _open(tester, 'kelele', share: _Share(CreativeShareOutcome.dismissed));
      await tapVisible(tester, find.byKey(const Key('prep-request')));
      expect(find.textContaining("couldn't open"), findsNothing);
    });

    testWidgets('the message can be copied instead', (tester) async {
      final phone = await _open(tester, 'tumalock');
      await tapVisible(tester, find.byKey(const Key('prep-copy-message')));
      expect(phone.copied.single, requestMessage(providerName: 'TumaLock', requirements: _target('tumalock').requirements));
      expect(find.text('Message copied'), findsOneWidget);
    });
  });

  group('copying what was prepared', () {
    Future<_Phone> ready(WidgetTester tester) async {
      final phone = await _open(tester, 'tumalock', role: TransactionRole.buying);
      await fillAndReview(tester, role: null, name: 'Jane Wanjiku', phone: '0712 345 678', email: 'jane@example.com');
      return phone;
    }

    testWidgets('copy all puts the labelled details on the clipboard', (tester) async {
      final phone = await ready(tester);
      await tapVisible(tester, find.byKey(const Key('prep-copy-all')));
      expect(phone.copied, ['Full name: Jane Wanjiku\nPhone: 0712345678\nEmail: jane@example.com']);
      expect(find.text('Details copied'), findsOneWidget);
    });

    testWidgets('each field copies on its own, and only that field', (tester) async {
      final phone = await ready(tester);
      await tapVisible(tester, find.byKey(const Key('prep-copy-name')));
      await tapVisible(tester, find.byKey(const Key('prep-copy-phone')));
      await tapVisible(tester, find.byKey(const Key('prep-copy-email')));
      expect(phone.copied, ['Jane Wanjiku', '0712345678', 'jane@example.com']);
    });

    testWidgets('the default copy goes to the real clipboard', (tester) async {
      usePhoneView(tester);
      String? onClipboard;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (c) async {
        if (c.method == 'Clipboard.setData') onClipboard = (c.arguments as Map)['text'] as String;
        return null;
      });
      addTearDown(() => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, null));
      await tester.pumpWidget(MaterialApp(home: TransactionPreparationScreen(
          target: _target('tumalock'), initialRole: TransactionRole.buying, animateBackground: false)));
      await settle(tester);
      await fillAndReview(tester, role: null, name: 'Jane Wanjiku', phone: '0712345678', email: 'jane@example.com');
      await tapVisible(tester, find.byKey(const Key('prep-copy-phone')));
      expect(onClipboard, '0712345678');
    });

    testWidgets('a clipboard that fails says so instead of claiming it copied', (tester) async {
      usePhoneView(tester);
      await tester.pumpWidget(MaterialApp(home: TransactionPreparationScreen(
        target: _target('tumalock'), initialRole: TransactionRole.buying, animateBackground: false,
        services: PreparationServices(copy: (_) async => throw PlatformException(code: 'nope')),
      )));
      await settle(tester);
      await fillAndReview(tester, role: null, name: 'Jane Wanjiku', phone: '0712345678', email: 'jane@example.com');
      await tapVisible(tester, find.byKey(const Key('prep-copy-all')));
      expect(find.textContaining("Couldn't copy"), findsOneWidget);
      expect(find.text('Details copied'), findsNothing);
    });

    testWidgets('a provider that needs nothing can go ahead with nothing, and says so', (tester) async {
      final phone = await _open(tester, 'aminitrust', role: TransactionRole.selling);
      await fillAndReview(tester, role: null);
      expect(find.byKey(const Key('prep-summary-empty')), findsOneWidget);
      expect(find.byKey(const Key('prep-copy-all')), findsNothing, reason: 'nothing to copy');
      await tapVisible(tester, find.byKey(const Key('prep-continue')));
      expect(phone.opened, [Uri.parse('https://aminitrust.com/')]);
    });

    testWidgets('the details are still here after the provider opens, to copy from', (tester) async {
      final phone = await ready(tester);
      await tapVisible(tester, find.byKey(const Key('prep-continue')));
      expect(phone.opened, [Uri.parse('https://www.tumalock.com/')]);
      expect(find.byType(TransactionPreparationScreen), findsOneWidget, reason: 'the screen stays under the browser');
      await tapVisible(tester, find.byKey(const Key('prep-copy-all')));
      expect(phone.copied.single, contains('Jane Wanjiku'));
    });
  });

  // ═══ Opening the provider ══════════════════════════════════════════════════

  group('continuing to the provider', () {
    testWidgets('only the official https address of the selected provider is opened, and only on Continue', (tester) async {
      for (final (id, url) in [
        ('kenyaescrow', 'https://kenyaescrow.com/'), ('kelele', 'https://kelele.co.ke/escrow.html'),
        ('aminitrust', 'https://aminitrust.com/'), ('tumalock', 'https://www.tumalock.com/'),
      ]) {
        final phone = await _open(tester, id, role: TransactionRole.buying);
        expect(phone.opened, isEmpty, reason: '$id: nothing opens when the screen opens');
        await fillAndReview(tester, role: null, name: 'Jane Wanjiku', phone: '0712345678', email: 'jane@example.com');
        expect(phone.opened, isEmpty, reason: '$id: nor on review');
        await tapVisible(tester, find.byKey(const Key('prep-continue')));
        expect(phone.opened, [Uri.parse(url)], reason: id);
        expect(Uri.parse(url).scheme, 'https');
      }
    });

    test('no screen launches a provider\u2019s address itself: one call does, behind Continue, and one opens documents', () {
      String code(File f) => f.readAsStringSync().split('\n').where((l) => !l.trimLeft().startsWith('//')).join('\n');
      final files = [
        ...Directory('lib/features/safe_payment').listSync().whereType<File>(),
        File('lib/screens/zeno_screen.dart'),
      ];
      final launching = [
        for (final f in files)
          if (code(f).contains('launchUrl(') || code(f).contains('package:url_launcher')) f.uri.pathSegments.last,
      ]..sort();
      expect(launching, ['provider_widgets.dart', 'transaction_preparation.dart'],
          reason: 'the escrow screens, the comparison, the detail page, the safe-payment sheet and Zeno do not launch');

      // The screen's only launch is the Continue button's.
      expect('_services.launch('.allMatches(code(File('lib/features/safe_payment/transaction_preparation_screen.dart'))).length, 1);
      // provider_widgets.dart launches in one place, and it is the document opener, not the site opener.
      final widgets = code(File('lib/features/safe_payment/provider_widgets.dart'));
      expect('launchUrl('.allMatches(widgets).length, 1);
      expect(widgets.indexOf('launchUrl('), greaterThan(widgets.indexOf('Future<bool> openProviderDocument(')));
    });

    testWidgets('a browser that cannot open says where to go', (tester) async {
      usePhoneView(tester);
      await tester.pumpWidget(MaterialApp(home: TransactionPreparationScreen(
        target: _target('kenyaescrow'), initialRole: TransactionRole.buying, animateBackground: false,
        services: PreparationServices(openUrl: (_) async => false),
      )));
      await settle(tester);
      await prepareAndContinue(tester, role: null);
      expect(find.text('Open kenyaescrow.com in your browser.'), findsOneWidget);
    });

    testWidgets('an address that is not on the provider\u2019s own domain never gets as far as the screen', (tester) async {
      usePhoneView(tester);
      final opened = <Uri>[];
      late BuildContext ctx;
      await tester.pumpWidget(MaterialApp(home: Scaffold(body: Builder(builder: (c) {
        ctx = c;
        return const SizedBox();
      }))));
      const real = ProviderTarget(id: 'kenyaescrow', name: 'Kenya Escrow', domain: 'kenyaescrow.com',
          websiteUrl: 'https://kenyaescrow.com/');
      expect(real.hasOfficialAddress, isTrue);
      for (final bad in [
        'https://kenyaescrow.com.evil.example/', 'https://kenyaescrow.com@evil.example/', 'http://kenyaescrow.com/',
        'https://evilkenyaescrow.com/', 'https://kenyaescrow.com:8443/', 'https://xn--kenyaescrw-8cf.com/',
        'https://escrowkenya.com/', 'javascript:alert(1)', '//kenyaescrow.com/', '',
      ]) {
        final target = ProviderTarget(id: 'kenyaescrow', name: 'Kenya Escrow', domain: 'kenyaescrow.com', websiteUrl: bad);
        expect(target.hasOfficialAddress, isFalse, reason: bad);
        unawaited(openProviderWithPreparation(ctx, target, services: PreparationServices(openUrl: (u) async {
          opened.add(u);
          return true;
        })));
        await tester.pump();
        expect(find.byType(TransactionPreparationScreen), findsNothing, reason: bad);
      }
      expect(opened, isEmpty);
      expect(find.textContaining("is not Kenya Escrow's own website"), findsOneWidget);
    });

    testWidgets('the screen re-checks the address at the moment of opening', (tester) async {
      // A target whose address stopped being official after the screen opened cannot be reached through
      // the public entry point, so build the screen directly to prove the second lock is there.
      usePhoneView(tester);
      final opened = <Uri>[];
      const bad = ProviderTarget(id: 'kenyaescrow', name: 'Kenya Escrow', domain: 'kenyaescrow.com',
          websiteUrl: 'https://kenyaescrow.com.evil.example/');
      await tester.pumpWidget(MaterialApp(home: TransactionPreparationScreen(
        target: bad, initialRole: TransactionRole.buying, animateBackground: false,
        services: PreparationServices(openUrl: (u) async {
          opened.add(u);
          return true;
        }),
      )));
      await settle(tester);
      await prepareAndContinue(tester, role: null);
      expect(opened, isEmpty);
      expect(find.textContaining("is not Kenya Escrow's own website"), findsOneWidget);
    });
  });

  // ═══ Zeno's link ═══════════════════════════════════════════════════════════

  group("Zeno's provider link", () {
    test('the link carries the provider, the side and the domain, and drops what is malformed', () {
      final link = ZenoLink.fromJson({
        'label': 'Open Kenya Escrow', 'url': 'https://kenyaescrow.com/', 'provider_id': 'kenyaescrow',
        'role': 'selling', 'canonical_domain': 'KenyaEscrow.com',
      })!;
      expect((link.label, link.url.host, link.providerId, link.role, link.canonicalDomain),
          ('Open Kenya Escrow', 'kenyaescrow.com', 'kenyaescrow', 'selling', 'kenyaescrow.com'));
      final bad = ZenoLink.fromJson({
        'label': 'Open', 'url': 'https://kenyaescrow.com/', 'provider_id': 'Kenya Escrow!', 'role': 'buyer',
        'canonical_domain': '  ',
      })!;
      expect((bad.providerId, bad.role, bad.canonicalDomain), (null, null, null));
      final older = ZenoLink.fromJson({'label': 'Open', 'url': 'https://kenyaescrow.com/'})!;
      expect((older.providerId, older.role), (null, null), reason: 'a server that predates the metadata');
      expect(ZenoLink.fromJson({'label': 'Open', 'url': 'http://kenyaescrow.com/'}), isNull, reason: 'not https');
    });

    Future<({_Phone phone, ScaffoldMessengerState messenger})> openLink(
      WidgetTester tester, {
      String? providerId = 'kenyaescrow',
      String url = 'https://kenyaescrow.com/',
      String? domain = 'kenyaescrow.com',
      String? role = 'buying',
      Result<ProviderDirectory>? directory,
    }) async {
      usePhoneView(tester);
      final phone = _Phone();
      late BuildContext ctx;
      await tester.pumpWidget(MaterialApp(home: Scaffold(body: Builder(builder: (c) {
        ctx = c;
        return const SizedBox();
      }))));
      // Not awaited: the Future completes when the preparation screen is closed, which is the
      // person's choice. (A refusal completes at once; settle lets either finish what it does.)
      unawaited(openProviderFromLink(
        ctx,
        url: Uri.parse(url),
        providerId: providerId,
        canonicalDomain: domain,
        role: TransactionRole.fromWire(role),
        repository: _Repo(directory ?? Success(_directory())),
        services: phone.services,
      ));
      await settle(tester);
      return (phone: phone, messenger: ScaffoldMessenger.of(ctx));
    }

    testWidgets('a link for each provider and side opens that provider\u2019s preparation, with the side already chosen',
        (tester) async {
      for (final (id, url, domain) in [
        ('kenyaescrow', 'https://kenyaescrow.com/', 'kenyaescrow.com'),
        ('kelele', 'https://kelele.co.ke/escrow.html', 'kelele.co.ke'),
        ('aminitrust', 'https://aminitrust.com/', 'aminitrust.com'),
        ('tumalock', 'https://www.tumalock.com/', 'tumalock.com'),
      ]) {
        for (final role in ['buying', 'selling']) {
          final r = await openLink(tester, providerId: id, url: url, domain: domain, role: role);
          expect(find.byType(TransactionPreparationScreen), findsOneWidget, reason: '$id/$role');
          expect(find.text(_directory().byId(id)!.name), findsWidgets);
          final other = role == 'buying' ? 'seller' : 'buyer';
          expect(find.text("You'll prepare the $other's details."), findsOneWidget, reason: '$id/$role');
          expect(r.phone.opened, isEmpty, reason: 'the link itself opens nothing');
        }
      }
    });

    testWidgets('Continue then opens the directory\u2019s own address for that provider', (tester) async {
      final r = await openLink(tester, providerId: 'aminitrust', url: 'https://aminitrust.com/', domain: 'aminitrust.com');
      await prepareAndContinue(tester, role: null, phone: '');
      expect(r.phone.opened, [Uri.parse('https://aminitrust.com/')]);
    });

    testWidgets('what opens is the directory\u2019s address, not a different path the message carried', (tester) async {
      final r = await openLink(tester, url: 'https://kenyaescrow.com/some/other/page?ref=chat');
      await prepareAndContinue(tester, role: null);
      expect(r.phone.opened, [Uri.parse('https://kenyaescrow.com/')]);
    });

    for (final c in <(String, Map<String, Object?>)>[
      ('a provider id the directory does not list', {'providerId': 'econfirm', 'url': 'https://econfirm.co.ke/', 'domain': 'econfirm.co.ke'}),
      ('a retired provider', {'providerId': 'lipasafe', 'url': 'https://lipasafe.co.ke/', 'domain': 'lipasafe.co.ke'}),
      ('the suspended look-alike', {'providerId': 'escrowkenya', 'url': 'https://escrowkenya.com/', 'domain': 'escrowkenya.com'}),
      ('an address on another domain than the provider\u2019s', {'providerId': 'kenyaescrow', 'url': 'https://kenyaescrow.com.evil.example/', 'domain': 'kenyaescrow.com'}),
      ('an address on a different provider\u2019s domain', {'providerId': 'kenyaescrow', 'url': 'https://aminitrust.com/', 'domain': 'kenyaescrow.com'}),
      ('a canonical domain that is not the directory\u2019s', {'providerId': 'kenyaescrow', 'url': 'https://kenyaescrow.com/', 'domain': 'evil.example'}),
      ('a domain and address that agree with each other but not the provider', {'providerId': 'kenyaescrow', 'url': 'https://evil.example/', 'domain': 'evil.example'}),
      ('a look-alike for the new providers', {'providerId': 'tumalock', 'url': 'https://tumalock.co.ke/', 'domain': 'tumalock.com'}),
      ('user-info hiding another host', {'providerId': 'aminitrust', 'url': 'https://aminitrust.com@evil.example/', 'domain': 'aminitrust.com'}),
    ]) {
      testWidgets('${c.$1}: nothing opens, not even the preparation screen', (tester) async {
        final m = c.$2;
        final r = await openLink(tester,
            providerId: m['providerId'] as String, url: m['url'] as String, domain: m['domain'] as String);
        expect(find.byType(TransactionPreparationScreen), findsNothing);
        expect(r.phone.opened, isEmpty);
        expect(find.textContaining('so it was not opened'), findsOneWidget);
      });
    }

    testWidgets('a link from a server that sends no provider id is matched by its address, or refused', (tester) async {
      final r = await openLink(tester, providerId: null, domain: null, url: 'https://www.tumalock.com/');
      expect(find.byType(TransactionPreparationScreen), findsOneWidget);
      expect(find.text('TumaLock'), findsWidgets);
      expect(r.phone.opened, isEmpty);
      await tester.pageBack();
      await tester.pump(const Duration(milliseconds: 400));
      final nope = await openLink(tester, providerId: null, domain: null, url: 'https://evil.example/');
      expect(find.byType(TransactionPreparationScreen), findsNothing);
      expect(nope.phone.opened, isEmpty);
    });

    testWidgets('with no directory to check against, nothing opens', (tester) async {
      final r = await openLink(tester, directory: const Failure('offline'));
      expect(find.byType(TransactionPreparationScreen), findsNothing);
      expect(r.phone.opened, isEmpty);
      expect(find.textContaining("Couldn't confirm that provider's official website"), findsOneWidget);
    });

    testWidgets('a link without a side asks which side, rather than guessing', (tester) async {
      await openLink(tester, role: null);
      expect(find.byType(TransactionPreparationScreen), findsOneWidget);
      expect(find.textContaining("Say whether you're buying or selling"), findsOneWidget);
    });
  });

  // ═══ Nothing leaves the phone ══════════════════════════════════════════════

  group('what was typed stays on the phone', () {
    const name = 'Zephaniah Mwangi-Testperson';
    const phoneNumber = '0722 987 654';
    const email = 'zephaniah.testperson@example.com';

    testWidgets('no request is made to BROKA while it is typed, picked, requested, copied and the provider opened',
        (tester) async {
      clearFakeRequests();
      final share = _Share();
      final phone = await _open(tester, 'tumalock',
          role: TransactionRole.buying, share: share, picker: _Picker(contact: const PickedContact(value: phoneNumber, name: name)));
      await tapVisible(tester, find.byKey(const Key('prep-pick-contact')));
      await typeInto(tester, const Key('prep-email'), email);
      await tapVisible(tester, find.byKey(const Key('prep-request')));
      await tapVisible(tester, find.byKey(const Key('prep-review')));
      await tapVisible(tester, find.byKey(const Key('prep-copy-all')));
      await tapVisible(tester, find.byKey(const Key('prep-continue')));
      expect(phone.opened, hasLength(1));
      expect(phone.copied.single, contains(name));
      expect(fakeRequests, isEmpty, reason: 'not one request: the details never touch the network');
    });

    testWidgets('the Zeno route asks the directory and nothing else, and carries none of the details', (tester) async {
      clearFakeRequests();
      setFakeRoute((u) => u.path == '/escrow-providers/compare' ? _fixture('directory_plain.json') : null);
      addTearDown(() => setFakeRoute(null));
      usePhoneView(tester);
      late BuildContext ctx;
      await tester.pumpWidget(MaterialApp(home: Scaffold(body: Builder(builder: (c) {
        ctx = c;
        return const SizedBox();
      }))));
      final phone = _Phone();
      unawaited(openProviderFromLink(ctx, url: Uri.parse('https://kenyaescrow.com/'), providerId: 'kenyaescrow',
          canonicalDomain: 'kenyaescrow.com', role: TransactionRole.buying,
          repository: ProviderDirectoryRepository(clock: () => _fetched), services: phone.services));
      await settle(tester);
      await prepareAndContinue(tester, role: null, name: name, phone: phoneNumber, email: email);
      final sent = fakeRequests.map((r) => '${r.method} ${r.uri} ${r.body}').join('\n');
      expect(fakeRequests.map((r) => r.uri.path).toSet(), {'/escrow-providers/compare'});
      for (final secret in [name, 'Zephaniah', '987', 'testperson', email]) {
        expect(sent.contains(secret), isFalse, reason: secret);
      }
    });

    test('the feature never imports the API client, a database, storage, logging or analytics', () {
      for (final file in [
        'counterparty_details.dart', 'contact_picker.dart', 'transaction_preparation.dart',
        'transaction_preparation_screen.dart',
      ]) {
        final src = File('lib/features/safe_payment/$file').readAsStringSync();
        final code = src.split('\n').where((l) => !l.trimLeft().startsWith('//')).join('\n');
        for (final forbidden in [
          'api_client', 'api_service', 'package:http', 'dart:io', 'shared_preferences', 'sqflite', 'secure_storage',
          'screen_cache', 'cache_store', 'firebase', 'analytics', 'debugPrint', 'print(', 'developer.log', 'log(',
          'File(', 'writeAsString', 'pushNamed', 'arguments:',
        ]) {
          expect(code.contains(forbidden), isFalse, reason: '$file must not use $forbidden');
        }
      }
    });

    test('nothing about the details is a route argument or is kept after the screen closes', () {
      final src = File('lib/features/safe_payment/transaction_preparation_screen.dart').readAsStringSync();
      expect(src, contains('_name.dispose()'));
      expect(src, contains('_phone.dispose()'));
      expect(src, contains('_email.dispose()'));
      // The only things handed to the screen are the provider, the side and the phone's abilities.
      final ctor = RegExp(r'const TransactionPreparationScreen\(\{([^}]*)\}\)').firstMatch(src)!.group(1)!;
      expect(ctor, allOf(contains('required this.target'), contains('this.initialRole'), contains('this.services')));
      expect(ctor, isNot(contains('details')));
    });

    testWidgets('leaving the screen forgets the details: a new one starts empty', (tester) async {
      await _open(tester, 'kelele', role: TransactionRole.buying);
      await fillAndReview(tester, role: null, name: 'Jane Wanjiku', phone: '0712345678');
      await tester.pumpWidget(const MaterialApp(home: SizedBox()));
      await _open(tester, 'kelele', role: TransactionRole.buying);
      expect(tester.widget<TextField>(find.byKey(const Key('prep-name'))).controller!.text, isEmpty);
      expect(tester.widget<TextField>(find.byKey(const Key('prep-phone'))).controller!.text, isEmpty);
    });

    testWidgets('it never asks for a PIN, OTP, password or card, and tells the person not to share one', (tester) async {
      await _open(tester, 'kelele');
      for (final label in ['PIN', 'OTP', 'Password', 'Card number']) {
        expect(find.widgetWithText(TextField, label), findsNothing);
      }
      await reveal(tester, find.byKey(const Key('prep-review'))); // the whole form is in the list now
      expect(find.byType(TextField), findsNWidgets(3), reason: 'name, phone and email, nothing else');
      await reveal(tester, find.byKey(const Key('prep-privacy'))); // the note is at the foot of a lazy list
      expect(find.textContaining('Never share a PIN, an OTP or a password'), findsOneWidget);
      expect(find.textContaining("BROKA doesn't save them, send them anywhere or message anyone for you"), findsOneWidget);
    });
  });
}

/// A directory that answers from a fixed result.
class _Repo extends ProviderDirectoryRepository {
  _Repo(this.answer);
  final Result<ProviderDirectory> answer;

  @override
  Future<Result<ProviderDirectory>> fetch({DirectoryQuery query = const DirectoryQuery(), bool forceRefresh = false}) async => answer;
}
