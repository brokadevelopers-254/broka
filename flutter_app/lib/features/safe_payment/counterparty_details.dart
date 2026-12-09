// What a person prepares about the OTHER party before opening an escrow
// provider's own website: their name, phone and email - and the rules for
// what each provider needs of them.
//
// Pure Dart, no widgets, so every rule here is tested directly
// (test/transaction_preparation_test.dart).
//
// WHAT THIS FILE IS NOT. BROKA does not move, hold or release anyone's money,
// and it never talks to the other person for you. Nothing here is sent to the
// BROKA backend, saved, or logged: the details live in the screen that
// collected them and go to the clipboard or the phone's share sheet only when
// the user presses a button (transaction_preparation_screen.dart). It does not
// read another BROKA user's phone number or email from their account either:
// the user types it, picks it from their own contacts, or asks for it.
//
// REQUIREMENTS ARE THE PROVIDER'S, AND MAY BE UNKNOWN. Each provider record
// says, per detail, "required", "optional", "not_required" or "unknown"
// (backend escrow_directory/schema.py transaction_setup). "Unknown" stays
// unknown here: it is shown as "Not documented" and is never treated as
// "optional" or "not needed" in what the screen says.

/// One detail about the other party.
enum CounterpartyField {
  fullName('Full name'),
  phone('Phone number'),
  email('Email address');

  const CounterpartyField(this.label);
  final String label;
}

/// How a provider treats one detail, as its own pages describe it.
enum FieldRequirement {
  required('Required'),
  optional('Optional'),
  notRequired('Not needed'),
  unknown('Not documented');

  const FieldRequirement(this.label);

  /// What the screen shows beside the field.
  final String label;

  /// Anything the server sends that is not one of the three known words is
  /// "unknown": a value this build cannot read is never read as a softer one.
  static FieldRequirement fromWire(Object? value) => switch (value) {
        'required' => FieldRequirement.required,
        'optional' => FieldRequirement.optional,
        'not_required' => FieldRequirement.notRequired,
        _ => FieldRequirement.unknown,
      };
}

/// Which side of the deal the person is on.
enum TransactionRole {
  buying,
  selling;

  /// The role a Zeno link names; null for anything else (an older server sends none).
  static TransactionRole? fromWire(Object? value) => switch (value) {
        'buying' => TransactionRole.buying,
        'selling' => TransactionRole.selling,
        _ => null,
      };

  /// The person whose details are being prepared.
  String get otherParty => this == TransactionRole.buying ? 'seller' : 'buyer';

  String get choiceLabel => this == TransactionRole.buying ? "I'm buying" : "I'm selling";
}

/// What a provider says it needs about the other party, and about accounts.
/// Read from the `transaction_setup` object of the directory's provider record
/// (GET /escrow-providers and GET /pricing/safe-payment carry the same one).
class SetupRequirements {
  const SetupRequirements({
    this.fullName = FieldRequirement.unknown,
    this.phone = FieldRequirement.unknown,
    this.email = FieldRequirement.unknown,
    this.buyerNeedsAccount,
    this.sellerNeedsAccount,
    this.notes = const [],
    this.verifiedByBroka = false,
  });

  /// Nothing documented: what a provider has when the server sent nothing.
  static const undocumented = SetupRequirements();

  final FieldRequirement fullName;
  final FieldRequirement phone;
  final FieldRequirement email;

  /// null = not documented.
  final bool? buyerNeedsAccount;
  final bool? sellerNeedsAccount;

  /// The provider's own statements worth knowing before preparing (a few short
  /// lines the directory writes, each attributed to the provider).
  final List<String> notes;

  /// True only when a BROKA administrator has recorded a verified review of the
  /// provider's terms. Until then these are what the provider publishes.
  final bool verifiedByBroka;

  FieldRequirement of(CounterpartyField field) => switch (field) {
        CounterpartyField.fullName => fullName,
        CounterpartyField.phone => phone,
        CounterpartyField.email => email,
      };

  /// Never throws: a missing or malformed object is "not documented".
  factory SetupRequirements.fromJson(Object? json) {
    if (json is! Map) return undocumented;
    final fields = json['counterparty_fields'] is Map ? json['counterparty_fields'] as Map : const {};
    final accounts = json['account_registration'] is Map ? json['account_registration'] as Map : const {};
    bool? flag(Object? v) => v is bool ? v : null;
    final notes = json['notes'];
    return SetupRequirements(
      fullName: FieldRequirement.fromWire(fields['full_name']),
      phone: FieldRequirement.fromWire(fields['phone']),
      email: FieldRequirement.fromWire(fields['email']),
      buyerNeedsAccount: flag(accounts['buyer']),
      sellerNeedsAccount: flag(accounts['seller']),
      notes: notes is List
          ? [for (final n in notes) if (n is String && n.trim().isNotEmpty) n.trim()].take(4).toList()
          : const [],
      verifiedByBroka: json['verified_by_broka'] == true,
    );
  }

  /// "No account needed" / "Account needed for both the buyer and the seller" /
  /// ... or "Not documented". [registrationRequired] is the record's own
  /// conditions.registration_required when the caller has it; it decides first
  /// (the server refuses a record that contradicts itself).
  String registrationSummary({bool? registrationRequired}) {
    final buyer = buyerNeedsAccount;
    final seller = sellerNeedsAccount;
    if (registrationRequired == false || (buyer == false && seller == false)) return 'No account needed';
    if (buyer == true && seller == true) return 'Account needed for both the buyer and the seller';
    if (buyer == true) {
      return seller == false
          ? 'The buyer needs an account; the seller does not'
          : 'The buyer needs an account; whether the seller does is not documented';
    }
    if (seller == true) {
      return buyer == false
          ? 'The seller needs an account; the buyer does not'
          : 'The seller needs an account; whether the buyer does is not documented';
    }
    if (seller == false) return "The seller doesn't need an account; whether the buyer does is not documented";
    if (buyer == false) return "The buyer doesn't need an account; whether the seller does is not documented";
    if (registrationRequired == true) return 'An account is needed';
    return 'Not documented';
  }
}

// ── Phone ─────────────────────────────────────────────────────────────────

/// A country whose numbers the screen can complete from a national number.
class PhoneCountry {
  const PhoneCountry(this.name, this.dialCode, {this.nationalDigits = 9});

  final String name;

  /// With the plus: "+254".
  final String dialCode;

  /// How many digits follow the code once the trunk "0" is dropped.
  final int nationalDigits;

  String get digits => dialCode.substring(1);
}

/// The markets BROKA's providers serve (the directory's COUNTRIES). Kenya is
/// the default.
const kPhoneCountries = [
  PhoneCountry('Kenya', '+254'),
  PhoneCountry('Uganda', '+256'),
  PhoneCountry('Tanzania', '+255'),
  PhoneCountry('Rwanda', '+250'),
];

const kDefaultPhoneCountry = PhoneCountry('Kenya', '+254');

/// A phone number the screen accepted.
class ParsedPhone {
  const ParsedPhone({required this.e164, required this.display, required this.copy});

  /// "+254712345678".
  final String e164;

  /// "+254 712 345 678", for reading.
  final String display;

  /// What "Copy phone" puts on the clipboard: Kenyan numbers in the local form
  /// the providers' own forms ask for ("0712345678"), everything else in full.
  final String copy;
}

final _phoneChars = RegExp(r'^\+?[0-9 ()\-.]+$');

/// [raw] as a phone number, or why not. An empty field is neither: whether
/// that matters is the provider's requirement, not this function's.
///
/// Accepts the ways people write a Kenyan number - 0712 345 678, 712345678,
/// 254712345678, +254 712 345 678, 00254712345678, even +254 0712345678 - and
/// a number of any other country with its code. A Kenyan number must be a
/// mobile one (07.. or 01..); the others only need the right length.
({ParsedPhone? phone, String? problem}) parsePhone(String raw, {PhoneCountry country = kDefaultPhoneCountry}) {
  final text = raw.trim();
  if (text.isEmpty) return (phone: null, problem: null);
  if (!_phoneChars.hasMatch(text)) {
    return (phone: null, problem: 'Use digits only, for example 0712 345 678.');
  }
  var digits = text.replaceAll(RegExp(r'[^0-9]'), '');
  final international = text.startsWith('+') || digits.startsWith('00');
  if (digits.startsWith('00')) digits = digits.substring(2);

  PhoneCountry? known;
  String national;
  if (international) {
    known = kPhoneCountries.cast<PhoneCountry?>().firstWhere(
          (c) => digits.startsWith(c!.digits),
          orElse: () => null,
        );
    if (known == null) {
      // A country this screen does not know: only its length can be checked.
      if (digits.length < 8 || digits.length > 15 || digits.startsWith('0')) {
        return (phone: null, problem: 'That number does not look right. Check the country code and the digits.');
      }
      return (phone: ParsedPhone(e164: '+$digits', display: '+$digits', copy: '+$digits'), problem: null);
    }
    national = digits.substring(known.digits.length);
  } else if (digits.startsWith('0')) {
    known = country;
    national = digits.substring(1);
  } else if (digits.startsWith(country.digits) && digits.length == country.digits.length + country.nationalDigits) {
    known = country;
    national = digits.substring(country.digits.length);
  } else {
    known = country;
    national = digits;
  }

  // "+254 0712 345 678": the trunk zero typed after the code.
  if (national.startsWith('0') && national.length == known.nationalDigits + 1) national = national.substring(1);

  if (national.length < known.nationalDigits) {
    return (phone: null, problem: 'That number is too short. A ${known.name} number has ${known.nationalDigits} digits after ${known.dialCode}.');
  }
  if (national.length > known.nationalDigits) {
    return (phone: null, problem: 'That number is too long. A ${known.name} number has ${known.nationalDigits} digits after ${known.dialCode}.');
  }
  if (known.dialCode == '+254' && !(national.startsWith('7') || national.startsWith('1'))) {
    return (phone: null, problem: 'A Kenyan mobile number starts with 07 or 01.');
  }
  final spaced = '${national.substring(0, 3)} ${national.substring(3, 6)} ${national.substring(6)}';
  final e164 = '${known.dialCode}$national';
  return (
    phone: ParsedPhone(
      e164: e164,
      display: '${known.dialCode} $spaced',
      copy: known.dialCode == '+254' ? '0$national' : e164,
    ),
    problem: null,
  );
}

// ── Email and name ────────────────────────────────────────────────────────

// The same shape the backend accepts for a provider's own contact address.
final _email = RegExp(r'^[A-Za-z0-9._%+\-]{1,64}@[A-Za-z0-9.\-]{1,190}\.[A-Za-z]{2,24}$');
final _control = RegExp(r'[\u0000-\u001f\u007f]');

/// Why [raw] is not an email address, or null (also for an empty field).
String? emailProblem(String raw) {
  final text = raw.trim();
  if (text.isEmpty) return null;
  if (text.length > 254 || text.contains('..') || !_email.hasMatch(text)) {
    return 'Enter a valid email address, like name@example.com.';
  }
  return null;
}

/// [raw] with its spaces tidied: no runs, none at the ends.
String tidyName(String raw) => raw.replaceAll(_control, ' ').trim().replaceAll(RegExp(r'\s+'), ' ');

/// Why [raw] is not a usable name, or null (also for an empty field).
String? nameProblem(String raw) {
  final text = tidyName(raw);
  if (text.isEmpty) return null;
  if (text.length < 2) return 'Enter their full name.';
  if (text.length > 80) return 'That name is too long.';
  if (text.contains('@') || !RegExp(r'\p{L}', unicode: true).hasMatch(text)) {
    return 'Enter their name, with letters.';
  }
  return null;
}

// ── Checking all three against a provider ─────────────────────────────────

/// The details once they have passed [checkDetails]: tidied, and the phone in
/// every form the screen needs. An empty detail is empty here.
class PreparedDetails {
  const PreparedDetails({this.fullName = '', this.phone, this.email = ''});

  static const empty = PreparedDetails();

  final String fullName;
  final ParsedPhone? phone;
  final String email;

  bool get isEmpty => fullName.isEmpty && phone == null && email.isEmpty;

  /// The lines of "Copy all details": only what was entered, labelled.
  String get copyAll => [
        if (fullName.isNotEmpty) 'Full name: $fullName',
        if (phone != null) 'Phone: ${phone!.copy}',
        if (email.isNotEmpty) 'Email: $email',
      ].join('\n');
}

class DetailsCheck {
  const DetailsCheck({required this.problems, required this.details});

  /// A message per field that is missing or wrong. Empty when the details can go ahead.
  final Map<CounterpartyField, String> problems;
  final PreparedDetails details;

  bool get ok => problems.isEmpty;
}

/// Checks what was typed against what [requirements] says the provider needs.
///
/// A REQUIRED field that is empty is a problem. A field the provider does not
/// require, or has not documented, may be left empty; but whatever IS typed
/// must be well formed, required or not - "not an email" is wrong anywhere.
DetailsCheck checkDetails({
  required String fullName,
  required String phone,
  required String email,
  required SetupRequirements requirements,
  PhoneCountry country = kDefaultPhoneCountry,
}) {
  final problems = <CounterpartyField, String>{};
  final name = tidyName(fullName);
  final mail = email.trim();
  final parsed = parsePhone(phone, country: country);

  void empty(CounterpartyField field, bool isEmpty) {
    if (isEmpty && requirements.of(field) == FieldRequirement.required) {
      problems[field] = 'Required: this provider needs the ${field.label.toLowerCase()}.';
    }
  }

  empty(CounterpartyField.fullName, name.isEmpty);
  empty(CounterpartyField.phone, phone.trim().isEmpty);
  empty(CounterpartyField.email, mail.isEmpty);
  final nameBad = nameProblem(fullName);
  if (nameBad != null) problems[CounterpartyField.fullName] = nameBad;
  if (parsed.problem != null) problems[CounterpartyField.phone] = parsed.problem!;
  final mailBad = emailProblem(email);
  if (mailBad != null) problems[CounterpartyField.email] = mailBad;

  return DetailsCheck(
    problems: problems,
    details: PreparedDetails(
      fullName: nameBad == null ? name : '',
      phone: parsed.phone,
      email: mailBad == null ? mail : '',
    ),
  );
}

// ── What is said to the other person ──────────────────────────────────────

/// The message "Request details" puts in the share sheet. BROKA never sends it:
/// the person chooses the app and the recipient and presses send themselves.
///
/// It asks for a full name and a phone number always (they are standard
/// preparation) and for an email only when the provider requires one. It says
/// nothing private about the sender, carries no link (BROKA's own advice is not
/// to trust a payment link someone sends you, so BROKA does not send one), and
/// tells the other person not to send a PIN, OTP or password.
String requestMessage({
  required String providerName,
  required SetupRequirements requirements,
}) {
  final wants = [
    'Your full name',
    'Your phone number',
    if (requirements.email == FieldRequirement.required) 'Your email address',
  ];
  return "Hi! I'd like us to use $providerName for this deal. To set it up I need a few details from you.\n"
      '\n'
      'Please reply with:\n'
      '${wants.map((w) => '• $w').join('\n')}\n'
      '\n'
      "Please don't send any PIN, OTP, password or payment link. I'll open $providerName myself.";
}
