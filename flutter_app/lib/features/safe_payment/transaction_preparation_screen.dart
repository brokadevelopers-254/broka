// Prepare the other party's details before opening an escrow provider's own
// website (transaction_preparation.dart is the way in).
//
// Two steps on one screen:
//
//   1. GET THE DETAILS. Which side you are on; then the other person's full
//      name, phone and email, from your contacts (one number or address the
//      system picker hands over), from a message you send them yourself
//      ("Request details" opens the system share sheet and sends nothing), or
//      typed. Each field says what THIS provider needs of it: Required,
//      Optional, Not needed, or Not documented.
//   2. READY. The details as they will be used, to copy whole or field by
//      field, to edit, and the one button that opens the provider's website.
//
// PRIVACY. What is typed here is another person's name, phone and email. It
// lives in this screen's State and nowhere else: it is not sent to BROKA's
// servers (this file does not import the API client), not saved, not logged,
// and not put in a route argument or an analytics event. It reaches the
// clipboard or the share sheet only when a button is pressed. Leaving the
// screen forgets it; opening the provider does not (the screen stays under the
// browser, so the details are still here when you come back to copy them).
// BROKA also does not look anyone up: nothing is read from another BROKA
// user's account.
//
// WHAT THIS SCREEN IS NOT. It takes no payment, collects no PIN, OTP or
// password, and does not say the provider is verified or guaranteed: it shows
// the provider's review label as the server words it.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../main.dart';
import '../../theme/motion.dart';
import '../../widgets/constellation_background.dart';
import '../stores/data/creative_share.dart';
import '../stores/presentation/command_center/command_center.dart';
import 'contact_picker.dart';
import 'counterparty_details.dart';
import 'provider_directory.dart' show kRequiredNotice;
import 'provider_widgets.dart';
import 'preparation/deal_context.dart';
import 'preparation/preparation_session.dart';
import 'transaction_preparation.dart';
import 'safe_payment.dart' show openZenoEscrowGuide;

class TransactionPreparationScreen extends StatefulWidget {
  const TransactionPreparationScreen({
    super.key,
    required this.target,
    this.initialRole,
    this.services = const PreparationServices(),
    this.session,
    this.animateBackground = true,
  });

  final ProviderTarget target;

  /// The side the person is already known to be on (Zeno's walkthrough
  /// established it); null to ask.
  final TransactionRole? initialRole;
  final PreparationServices services;

  /// Deal-context preparation session (from "Prepare a deal" or a chat's
  /// Escrow journey). Null for standalone entry (e.g. Zeno's provider link),
  /// which keeps the original screen-only behaviour and remembers nothing.
  final PreparationSession? session;
  final bool animateBackground;

  @override
  State<TransactionPreparationScreen> createState() => _TransactionPreparationScreenState();
}

class _TransactionPreparationScreenState extends State<TransactionPreparationScreen> {
  final _name = TextEditingController();
  final _phone = TextEditingController();
  final _email = TextEditingController();
  final _nameFocus = FocusNode();
  final _phoneFocus = FocusNode();
  final _emailFocus = FocusNode();
  final _scroll = ScrollController();

  TransactionRole? _role;
  PhoneCountry _country = kDefaultPhoneCountry;
  bool _ready = false;
  bool _picking = false;
  Map<CounterpartyField, String> _problems = const {};
  String? _roleProblem;
  String? _contactMessage;
  PreparedDetails _details = PreparedDetails.empty;

  ProviderTarget get _target => widget.target;
  SetupRequirements get _needs => _target.requirements;
  PreparationServices get _services => widget.services;

  @override
  void initState() {
    super.initState();
    final session = widget.session;
    _role = widget.initialRole ?? session?.initialTransactionRole;
    if (session != null) {
      // Prefilled from the confirmed deal context / earlier keystrokes on
      // this session; the person can edit every one of them below.
      _name.text = session.fullName;
      _phone.text = session.phone;
      _email.text = session.email;
    }
  }

  void _rememberSessionContact() {
    final session = widget.session;
    if (session == null) return;
    session.rememberContact(fullName: _name.text, phone: _phone.text, email: _email.text);
  }

  @override
  void dispose() {
    // Keep session-typed values on this device if the person steps back to
    // change deal details and comes forward again on the same session.
    _rememberSessionContact();
    _name.dispose();
    _phone.dispose();
    _email.dispose();
    _nameFocus.dispose();
    _phoneFocus.dispose();
    _emailFocus.dispose();
    _scroll.dispose();
    super.dispose();
  }

  /// Reviewing, or going back to edit, swaps a tall form for a short summary
  /// (or back). Without this the list stays at its old offset - past the end of
  /// the new, shorter content - and the person is left looking at blank space.
  void _toTop() {
    if (!_scroll.hasClients) return;
    _scroll.jumpTo(0);
  }

  /// A failed Review must show what failed. The side-of-the-deal question is at
  /// the top of the screen and the Review button is below the form, so a missing
  /// side would otherwise be reported somewhere the person cannot see. Scroll up
  /// to it; failing that, put the cursor in the first field that needs fixing
  /// (focusing a field also scrolls it into view).
  void _showFirstProblem({required bool noRole, required Map<CounterpartyField, String> problems}) {
    if (noRole) {
      if (!_scroll.hasClients) return;
      if (BrokaMotion.reduced(context)) {
        _scroll.jumpTo(0);
      } else {
        _scroll.animateTo(0, duration: BrokaMotion.quick, curve: BrokaMotion.enter);
      }
      return;
    }
    for (final (field, node) in [
      (CounterpartyField.fullName, _nameFocus),
      (CounterpartyField.phone, _phoneFocus),
      (CounterpartyField.email, _emailFocus),
    ]) {
      if (problems.containsKey(field)) {
        node.requestFocus();
        return;
      }
    }
  }

  void _say(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(text)));
  }

  // ── Getting the details ────────────────────────────────────────────────

  void _chooseRole(TransactionRole role) => setState(() {
        _role = role;
        _roleProblem = null;
      });

  /// "Enter manually": the form is below; put the cursor in it.
  void _enterManually() {
    setState(() => _contactMessage = null);
    _nameFocus.requestFocus();
  }

  /// "Select contact" / "From contacts": the system picker hands over ONE
  /// number or address. Closing it is not an error and changes nothing; when
  /// it cannot be used, say so and leave the rest of the screen working.
  Future<void> _pickContact(ContactField field) async {
    if (_picking) return;
    setState(() {
      _picking = true;
      _contactMessage = null;
    });
    final picker = _services.contactPicker ?? const PlatformContactPicker();
    try {
      final picked = await picker.pick(field);
      if (!mounted) return;
      setState(() {
        _picking = false;
        if (picked == null) return; // closed without choosing: nothing changes
        switch (field) {
          case ContactField.phone:
            _phone.text = picked.value;
          case ContactField.email:
            _email.text = picked.value;
        }
        // The contact's name fills an empty name, never one already typed.
        if (picked.name != null && tidyName(_name.text).isEmpty) _name.text = picked.name!;
        _problems = {for (final e in _problems.entries) if (e.key != _fieldOf(field)) e.key: e.value};
      });
    } on ContactPickerException catch (e) {
      if (!mounted) return;
      setState(() {
        _picking = false;
        _contactMessage = switch (e.problem) {
          ContactPickerProblem.unavailable =>
            "This phone can't open your contacts from here. Type the details instead, or use Request details.",
          ContactPickerProblem.denied =>
            "Your contacts couldn't be opened. You can still type the details or use Request details.",
          ContactPickerProblem.failed =>
            "That contact couldn't be read. Try again, type the details, or use Request details.",
        };
      });
    }
  }

  CounterpartyField _fieldOf(ContactField field) =>
      field == ContactField.phone ? CounterpartyField.phone : CounterpartyField.email;

  String get _message => requestMessage(providerName: _target.name, requirements: _needs);

  /// "Request details": the system share sheet with a message asking the other
  /// person for them. Nothing is sent from here - the person picks the app and
  /// the recipient, and presses send themselves.
  Future<void> _requestDetails(BuildContext buttonContext) async {
    final box = buttonContext.findRenderObject() as RenderBox?;
    final origin = box == null || !box.hasSize ? null : box.localToGlobal(Offset.zero) & box.size;
    final outcome = await (_services.share ?? const DeviceCreativeShare()).text(_message, origin: origin);
    if (outcome == CreativeShareOutcome.failed) {
      _say("The share sheet couldn't open. Copy the message and paste it into WhatsApp or SMS.");
    }
  }

  Future<void> _copyText(String what, String text) async {
    try {
      await (_services.copy ?? (t) => Clipboard.setData(ClipboardData(text: t)))(text);
      _say('$what copied');
    } catch (_) {
      _say("Couldn't copy. Select the text and copy it by hand.");
    }
  }

  // ── Checking and continuing ────────────────────────────────────────────

  /// Review: the provider's own requirements decide what may be left empty;
  /// whatever is typed must be well formed.
  void _review() {
    final check = checkDetails(
      fullName: _name.text,
      phone: _phone.text,
      email: _email.text,
      requirements: _needs,
      country: _country,
    );
    final noRole = _role == null;
    setState(() {
      _problems = check.problems;
      _roleProblem = noRole ? "Choose whether you're buying or selling." : null;
      if (check.ok && !noRole) {
        _details = check.details;
        _ready = true;
      }
    });
    if (_ready && widget.session != null) {
      _rememberSessionContact();
      widget.session!.context = widget.session!.context.copyWith(
          role: _role == TransactionRole.buying ? 'buyer' : 'seller');
      unawaited(widget.session!.markDetailsConfirmed());
    }
    if (_ready) {
      _toTop();
    } else {
      _showFirstProblem(noRole: noRole, problems: check.problems);
    }
  }

  void _edit() {
    setState(() => _ready = false);
    _toTop();
  }

  /// The only place in this feature that opens a provider's website, and only
  /// from the person's press. The address is checked again here, at the moment
  /// of opening: it must still be https on this provider's own domain.
  Future<void> _continue() async {
    if (!_target.hasOfficialAddress) {
      _say("That address is not ${_target.name}'s own website, so it was not opened.");
      return;
    }
    final uri = Uri.parse(_target.websiteUrl);
    final opened = await _services.launch(uri);
    if (opened) {
      // Broka preparation state only: opening the provider's site is not
      // proof the provider accepted anything and no payment was made here.
      if (widget.session != null) unawaited(widget.session!.markReadyForProvider());
    } else {
      _say('Open ${uri.host} in your browser.');
    }
  }

  // ── Building ───────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      key: const Key('prep-screen'),
      backgroundColor: BrokaColors.bg,
      body: ConstellationBackground(
        animate: widget.animateBackground && !BrokaMotion.reduced(context),
        child: DecoratedBox(
          decoration: BoxDecoration(gradient: CcGradients.wash),
          child: Column(children: [
            CcCommandBar(
              leading: IconButton(
                tooltip: 'Back',
                icon: const Icon(Icons.arrow_back_ios_new_rounded, color: CcColors.ink, size: 19),
                onPressed: () => Navigator.of(context).maybePop(),
              ),
              title: const CcGradientText('Prepare your deal',
                  colors: [CcColors.violet, CcColors.blue],
                  glow: CcColors.violet,
                  style: TextStyle(fontSize: 19, height: 1.15, fontWeight: FontWeight.w900, letterSpacing: 0.3)),
              subtitle: Text('Before you open ${_target.name}',
                  style: CcText.caption.copyWith(color: CcColors.inkSoft)),
            ),
            Expanded(
              child: ListView(
                controller: _scroll,
                padding: EdgeInsets.fromLTRB(16, 6, 16, 40 + MediaQuery.paddingOf(context).bottom),
                children: [
                  if (widget.session != null) ...[
                    _DealContextPanel(
                      session: widget.session!,
                      onEdit: _editSessionContext,
                    ),
                    const SizedBox(height: 14),
                  ],
                  _ProviderPanel(target: _target),
                  const SizedBox(height: 14),
                  _rolePanel(),
                  const SizedBox(height: 14),
                  if (_ready) ..._readyPanels() else ..._editPanels(),
                  const SizedBox(height: 14),
                  _PrivacyNote(provider: _target.name, sessionMode: widget.session != null),
                  const SizedBox(height: 14),
                  const DisclosureBox(notice: kRequiredNotice, compact: true),
                ],
              ),
            ),
          ]),
        ),
      ),
    );
  }

  Widget _rolePanel() {
    final other = _role?.otherParty;
    return CcPanel(
      key: const Key('prep-role'),
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 16),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        const Text('Your side of the deal', style: CcText.titleSmall),
        const SizedBox(height: 4),
        Text(
          other == null
              ? "Say whether you're buying or selling, so the details are the right person's."
              : "You'll prepare the $other's details.",
          style: CcText.caption.copyWith(color: CcColors.inkSoft, height: 1.45),
        ),
        const SizedBox(height: 12),
        Wrap(spacing: 8, runSpacing: 8, children: [
          for (final role in TransactionRole.values)
            CcChip(
              key: Key('prep-role-${role.name}'),
              label: role.choiceLabel,
              selected: _role == role,
              onTap: () => _chooseRole(role),
            ),
        ]),
        if (_roleProblem != null)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(_roleProblem!, key: const Key('prep-role-problem'),
                style: const TextStyle(color: CcColors.dangerInk, fontSize: 12)),
          ),
      ]),
    );
  }

  // ── Step 1: get the details ────────────────────────────────────────────

  List<Widget> _editPanels() {
    final who = _role == null ? 'their' : "the ${_role!.otherParty}'s";
    return [
      CcPanel(
        key: const Key('prep-ways'),
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 16),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text('Get $who details', style: CcText.titleSmall),
          const SizedBox(height: 4),
          Text('Choose the easiest way. Nothing is sent for you.',
              style: CcText.caption.copyWith(color: CcColors.inkSoft)),
          const SizedBox(height: 12),
          CcButton(
            key: const Key('prep-pick-contact'),
            label: 'Select contact',
            icon: Icons.contacts_rounded,
            kind: CcButtonKind.secondary,
            expand: true,
            busy: _picking,
            onPressed: () => _pickContact(ContactField.phone),
          ),
          const SizedBox(height: 8),
          Builder(
            builder: (buttonContext) => CcButton(
              key: const Key('prep-request'),
              label: 'Request details',
              icon: Icons.ios_share_rounded,
              kind: CcButtonKind.secondary,
              expand: true,
              onPressed: () => _requestDetails(buttonContext),
            ),
          ),
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton.icon(
              key: const Key('prep-copy-message'),
              onPressed: () => _copyText('Message', _message),
              icon: const Icon(Icons.copy_rounded, size: 16),
              label: const Text('Copy the request message'),
            ),
          ),
          const SizedBox(height: 2),
          CcButton(
            key: const Key('prep-manual'),
            label: 'Enter manually',
            icon: Icons.edit_rounded,
            kind: CcButtonKind.secondary,
            expand: true,
            onPressed: _enterManually,
          ),
          if (_contactMessage != null) ...[
            const SizedBox(height: 10),
            CcNotice(
              key: const Key('prep-contact-message'),
              text: _contactMessage!,
              tone: CcTone.warning,
              icon: Icons.contacts_outlined,
            ),
          ],
        ]),
      ),
      const SizedBox(height: 14),
      CcPanel(
        key: const Key('prep-form'),
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 18),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text("${_role == null ? 'Their' : "The ${_role!.otherParty}'s"} details", style: CcText.titleSmall),
          const SizedBox(height: 2),
          Text(
            _needs.verifiedByBroka
                ? "What ${_target.name} needs, as BROKA has checked it."
                : "What ${_target.name} says it needs. BROKA hasn't verified this yet.",
            key: const Key('prep-verified-note'),
            style: CcText.caption.copyWith(color: CcColors.inkSoft, height: 1.45),
          ),
          _FieldLabel(label: 'Full name', field: CounterpartyField.fullName, requirement: _needs.fullName),
          _input(
            key: const Key('prep-name'),
            controller: _name,
            focusNode: _nameFocus,
            hint: 'e.g. Jane Wanjiku',
            keyboardType: TextInputType.name,
            capitalization: TextCapitalization.words,
            problem: _problems[CounterpartyField.fullName],
          ),
          _FieldLabel(label: 'Phone number', field: CounterpartyField.phone, requirement: _needs.phone),
          Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            _CountryButton(
              key: const Key('prep-phone-country'),
              country: _country,
              onChanged: (c) => setState(() => _country = c),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: _input(
                key: const Key('prep-phone'),
                controller: _phone,
                focusNode: _phoneFocus,
                hint: _country.dialCode == '+254' ? '0712 345 678' : 'Their number',
                keyboardType: TextInputType.phone,
                problem: _problems[CounterpartyField.phone],
              ),
            ),
          ]),
          _FieldLabel(label: 'Email address', field: CounterpartyField.email, requirement: _needs.email),
          _input(
            key: const Key('prep-email'),
            controller: _email,
            focusNode: _emailFocus,
            hint: 'name@example.com',
            keyboardType: TextInputType.emailAddress,
            problem: _problems[CounterpartyField.email],
          ),
          if (_needs.email != FieldRequirement.notRequired)
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                key: const Key('prep-pick-email'),
                onPressed: _picking ? null : () => _pickContact(ContactField.email),
                icon: const Icon(Icons.alternate_email_rounded, size: 16),
                label: const Text('Pick the email from contacts'),
              ),
            ),
          const SizedBox(height: 14),
          CcButton(
            key: const Key('prep-review'),
            label: 'Review details',
            icon: Icons.fact_check_rounded,
            expand: true,
            onPressed: _review,
          ),
        ]),
      ),
      if (_needs.notes.isNotEmpty || _target.caveats.isNotEmpty) ...[
        const SizedBox(height: 14),
        _GoodToKnow(notes: _needs.notes),
      ],
    ];
  }

  Widget _input({
    required Key key,
    required TextEditingController controller,
    required String hint,
    FocusNode? focusNode,
    TextInputType? keyboardType,
    TextCapitalization capitalization = TextCapitalization.none,
    String? problem,
  }) {
    OutlineInputBorder edge(Color color, [double width = 1]) => OutlineInputBorder(
          borderRadius: BorderRadius.circular(CcRadius.md),
          borderSide: BorderSide(color: color, width: width),
        );
    return TextField(
      key: key,
      controller: controller,
      onChanged: (_) => _rememberSessionContact(),
      focusNode: focusNode,
      keyboardType: keyboardType,
      textCapitalization: capitalization,
      // Another person's details: no suggestions or autocorrect learning them,
      // and no autofill offering the user's OWN name or number in their place.
      autocorrect: false,
      enableSuggestions: false,
      autofillHints: null,
      maxLength: 120,
      buildCounter: (_, {required currentLength, required isFocused, maxLength}) => null,
      style: CcText.body.copyWith(color: CcColors.ink, fontSize: 14.5),
      cursorColor: CcColors.violetInk,
      decoration: InputDecoration(
        hintText: hint,
        hintStyle: CcText.body.copyWith(color: CcColors.inkFaint, fontSize: 14),
        errorText: problem,
        errorStyle: const TextStyle(color: CcColors.dangerInk, fontSize: 12),
        errorMaxLines: 3,
        filled: true,
        fillColor: CcColors.sunken,
        isDense: true,
        contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
        border: edge(CcColors.hairlineStrong),
        enabledBorder: edge(CcColors.hairlineStrong),
        focusedBorder: edge(CcColors.violet, 1.4),
        errorBorder: edge(CcColors.danger),
        focusedErrorBorder: edge(CcColors.danger, 1.4),
      ),
    );
  }

  Future<void> _editSessionContext() async {
    final session = widget.session!;
    final itemCtrl = TextEditingController(text: session.context.itemDescription);
    final amountCtrl = TextEditingController(
        text: session.context.agreedAmount == null
            ? ''
            : formatDealAmount(session.context.agreedAmount!).replaceAll(',', ''));
    String? amountErr;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: CcColors.raised,
      shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(20))),
      builder: (sheet) => StatefulBuilder(builder: (sheet, setSheet) {
        return Padding(
          padding: EdgeInsets.fromLTRB(
              20, 18, 20, 22 + MediaQuery.viewInsetsOf(sheet).bottom),
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('Edit deal details', style: CcText.title.copyWith(fontSize: 17)),
            const SizedBox(height: 4),
            Text('${session.target.name} stays your selected provider. Leave blank only if still needed.',
                style: CcText.caption.copyWith(color: CcColors.inkSoft)),
            const SizedBox(height: 14),
            TextField(
              key: const Key('context-edit-item'),
              controller: itemCtrl,
              decoration: const InputDecoration(
                  labelText: 'Item or service', border: OutlineInputBorder()),
            ),
            const SizedBox(height: 12),
            TextField(
              key: const Key('context-edit-amount'),
              controller: amountCtrl,
              keyboardType: const TextInputType.numberWithOptions(decimal: true),
              decoration: InputDecoration(
                  labelText: 'Agreed amount (${session.context.currency})',
                  errorText: amountErr,
                  border: const OutlineInputBorder()),
            ),
            const SizedBox(height: 16),
            CcButton(
              key: const Key('context-edit-save'),
              label: 'Save deal details',
              expand: true,
              onPressed: () {
                final raw = amountCtrl.text.replaceAll(',', '').trim();
                final val = double.tryParse(raw);
                if (raw.isNotEmpty && (val == null || val <= 0)) {
                  setSheet(() => amountErr = 'Enter a valid amount, or leave it blank.');
                  return;
                }
                Navigator.of(sheet).pop();
              },
            ),
          ]),
        );
      }),
    ).whenComplete(() {
      final itemText = itemCtrl.text.trim();
      final val = double.tryParse(amountCtrl.text.replaceAll(',', '').trim());
      session.context = session.context.copyWith(
        itemDescription: itemText,
        agreedAmount: val != null && val > 0 ? val : null,
      );
      unawaited(session.persist(
          status: session.context.isComplete
              ? PreparationLifecycle.detailsConfirmed
              : PreparationLifecycle.draft));
      itemCtrl.dispose();
      amountCtrl.dispose();
      if (mounted) setState(() {});
    });
  }

  // ── Step 2: ready ──────────────────────────────────────────────────────

  List<Widget> _readyPanels() {
    final d = _details;
    return [
      CcPanel(
        key: const Key('prep-summary'),
        accent: CcColors.success,
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 16),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            const CcIconBadge(icon: Icons.check_circle_rounded, tone: CcTone.success, size: 34),
            const SizedBox(width: 10),
            Expanded(
              child: Text("${_role!.otherParty[0].toUpperCase()}${_role!.otherParty.substring(1)}'s details",
                  style: CcText.titleSmall),
            ),
          ]),
          const SizedBox(height: 12),
          if (d.isEmpty)
            Text("No details entered. You can go on, and add them on ${_target.name}'s own website if it asks.",
                key: const Key('prep-summary-empty'),
                style: CcText.caption.copyWith(color: CcColors.inkSoft))
          else ...[
            if (d.fullName.isNotEmpty)
              _DetailRow(label: 'Full name', value: d.fullName, copyKey: const Key('prep-copy-name'),
                  onCopy: () => _copyText('Name', d.fullName)),
            if (d.phone != null)
              _DetailRow(label: 'Phone', value: d.phone!.display, copyKey: const Key('prep-copy-phone'),
                  onCopy: () => _copyText('Phone', d.phone!.copy)),
            if (d.email.isNotEmpty)
              _DetailRow(label: 'Email', value: d.email, copyKey: const Key('prep-copy-email'),
                  onCopy: () => _copyText('Email', d.email)),
          ],
          const SizedBox(height: 10),
          Row(children: [
            if (!d.isEmpty)
              Expanded(
                child: CcButton(
                  key: const Key('prep-copy-all'),
                  label: 'Copy all details',
                  icon: Icons.copy_all_rounded,
                  kind: CcButtonKind.secondary,
                  compact: true,
                  expand: true,
                  onPressed: () => _copyText('Details', d.copyAll),
                ),
              ),
            if (!d.isEmpty) const SizedBox(width: 8),
            Expanded(
              child: CcButton(
                key: const Key('prep-edit'),
                label: 'Edit details',
                icon: Icons.edit_rounded,
                kind: CcButtonKind.secondary,
                compact: true,
                expand: true,
                onPressed: _edit,
              ),
            ),
          ]),
        ]),
      ),
      const SizedBox(height: 14),
      CcPanel(
        key: const Key('prep-go'),
        glow: true,
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 16),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text('Ready to open ${_target.name}', style: CcText.titleSmall),
          const SizedBox(height: 4),
          Text(
            "This opens ${_target.site} in your browser. BROKA doesn't take the payment: you set the deal up on "
            "${_target.name}'s own website, and your details stay here to copy from.",
            style: CcText.caption.copyWith(color: CcColors.inkSoft, height: 1.45),
          ),
          const SizedBox(height: 12),
          CcButton(
            key: const Key('prep-continue'),
            label: 'Continue to provider',
            icon: Icons.open_in_new_rounded,
            expand: true,
            onPressed: _continue,
          ),
          const SizedBox(height: 8),
          CcButton(
            key: const Key('prep-zeno-guide'),
            label: 'Ask Zeno to guide me with examples',
            icon: Icons.auto_awesome_rounded,
            kind: CcButtonKind.secondary,
            compact: true,
            expand: true,
            onPressed: () => openZenoEscrowGuide(
              context,
              prompt: 'Walk me through paying with ${_target.name}',
              target: _target,
              dealContext: widget.session?.context,
            ),
          ),
        ]),
      ),
      if (_needs.notes.isNotEmpty || _target.caveats.isNotEmpty) ...[
        const SizedBox(height: 14),
        _GoodToKnow(notes: _needs.notes),
      ],
    ];
  }
}

// ── Pieces ──────────────────────────────────────────────────────────────────

/// The provider this is about: who it is, where its site is, whether an
/// account is needed, and any look-alike to be careful of.
/// Identifies the deal this preparation is for, what is confirmed and what
/// is still needed. Labels say "Preparation" so Broka's lifecycle is never
/// read as a provider accepting a deal or receiving payment.
class _DealContextPanel extends StatelessWidget {
  const _DealContextPanel({required this.session, required this.onEdit});
  final PreparationSession session;
  final VoidCallback onEdit;

  @override
  Widget build(BuildContext context) {
    final c = session.context;
    final who = c.counterpartyName.trim().isNotEmpty ? c.counterpartyName.trim() : 'your counterparty';
    final item = c.itemDescription.trim().isNotEmpty ? c.itemDescription.trim() : 'Still needed';
    final role = switch (c.role) {
      'buyer' => 'Buyer',
      'seller' => 'Seller',
      _ => 'Still needed',
    };
    final amount = c.agreedAmount != null && c.agreedAmount! > 0
        ? '${c.currency} ${formatDealAmount(c.agreedAmount!)}'
        : 'Still needed';
    final anyMissing = item == 'Still needed' || role == 'Still needed' || amount == 'Still needed';

    return CcPanel(
      key: const Key('prep-deal-context'),
      accent: CcColors.violet,
      glow: true,
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text('Prepare your deal with $who', key: const Key('prep-context-title'),
            style: CcText.title.copyWith(fontSize: 17)),
        const SizedBox(height: 10),
        Text('Provider: ${session.target.name}', key: const Key('prep-context-provider'),
            style: CcText.body.copyWith(color: CcColors.ink, fontSize: 13.5)),
        const SizedBox(height: 4),
        Text('Item: $item', key: const Key('prep-context-item'),
            style: CcText.body.copyWith(
                color: item == 'Still needed' ? CcColors.warningInk : CcColors.ink, fontSize: 13.5)),
        const SizedBox(height: 4),
        Text('Your role: $role', key: const Key('prep-context-role'),
            style: CcText.body.copyWith(
                color: role == 'Still needed' ? CcColors.warningInk : CcColors.ink, fontSize: 13.5)),
        const SizedBox(height: 4),
        Text('Agreed amount: $amount', key: const Key('prep-context-amount'),
            style: CcText.body.copyWith(
                color: amount == 'Still needed' ? CcColors.warningInk : CcColors.ink, fontSize: 13.5)),
        const SizedBox(height: 8),
        Text('Preparation: ${session.lifecycle.label}', key: const Key('prep-context-status'),
            style: CcText.caption.copyWith(color: CcColors.successInk, fontWeight: FontWeight.w700)),
        const SizedBox(height: 6),
        Text('Preparing a deal is not starting an escrow transaction. No payment is made here and the provider knows nothing until you set it up on their own site.',
            style: CcText.caption.copyWith(color: CcColors.inkSoft, height: 1.4)),
        if (anyMissing) ...[
          const SizedBox(height: 8),
          Text('Some deal details are still needed. Add them before you continue if you have them.',
              key: const Key('prep-context-missing-note'),
              style: CcText.caption.copyWith(color: CcColors.warningInk, height: 1.35)),
        ],
        const SizedBox(height: 6),
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton.icon(
            key: const Key('prep-edit-context'),
            onPressed: onEdit,
            icon: const Icon(Icons.edit_rounded, size: 16),
            label: const Text('Edit deal details'),
          ),
        ),
      ]),
    );
  }
}

class _ProviderPanel extends StatelessWidget {
  const _ProviderPanel({required this.target});
  final ProviderTarget target;

  @override
  Widget build(BuildContext context) {
    return CcPanel(
      key: const Key('prep-provider'),
      accent: BrokaColors.neonGreen,
      toneStrength: 0.9,
      glow: true,
      radius: CcRadius.xl,
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 14),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          ExcludeSemantics(child: ProviderLogo(name: target.name, size: 44)),
          const SizedBox(width: 12),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(target.name, key: const Key('prep-provider-name'),
                  style: CcText.title.copyWith(fontSize: 17, fontWeight: FontWeight.w800)),
              const SizedBox(height: 3),
              Row(children: [
                const Icon(Icons.language_rounded, size: 13, color: CcColors.blueInk),
                const SizedBox(width: 4),
                Flexible(
                  child: Text(target.site,
                      key: const Key('prep-provider-site'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(color: CcColors.blueInk, fontSize: 12, fontWeight: FontWeight.w600)),
                ),
              ]),
            ]),
          ),
        ]),
        if (target.reviewLabel.isNotEmpty) ...[
          const SizedBox(height: 10),
          Text(target.reviewLabel, key: const Key('prep-review-label'),
              style: CcText.caption.copyWith(color: CcColors.inkSoft, fontWeight: FontWeight.w700)),
        ],
        const SizedBox(height: 10),
        Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Icon(Icons.badge_outlined, size: 16, color: CcColors.inkMuted),
          const SizedBox(width: 8),
          Expanded(
            child: Text(target.registrationLine,
                key: const Key('prep-registration'),
                style: CcText.body.copyWith(color: CcColors.ink, fontSize: 13, height: 1.4)),
          ),
        ]),
        for (final caveat in target.caveats) WarningLine(caveat),
      ]),
    );
  }
}

class _GoodToKnow extends StatelessWidget {
  const _GoodToKnow({required this.notes});
  final List<String> notes;

  @override
  Widget build(BuildContext context) {
    if (notes.isEmpty) return const SizedBox.shrink();
    return CcPanel(
      key: const Key('prep-notes'),
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 12),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        const Text('Good to know', style: CcText.titleSmall),
        const SizedBox(height: 8),
        for (final note in notes)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              const Padding(
                padding: EdgeInsets.only(top: 6, right: 9),
                child: Icon(Icons.circle, size: 5, color: CcColors.inkMuted),
              ),
              Expanded(child: Text(note, style: CcText.caption.copyWith(color: CcColors.inkSoft, height: 1.45))),
            ]),
          ),
      ]),
    );
  }
}

class _PrivacyNote extends StatelessWidget {
  const _PrivacyNote({required this.provider, this.sessionMode = false});
  final String provider;
  final bool sessionMode;

  @override
  Widget build(BuildContext context) => sessionMode
      ? const CcNotice(
          key: Key('prep-privacy'),
          icon: Icons.lock_outline_rounded,
          title: 'Only your deal summary is saved to Broka',
          text: "To help you resume, BROKA remembers the item, amount, role and provider on your account. Their contact details stay on this device. BROKA never messages anyone for you.",
        )
      : CcNotice(
        key: const Key('prep-privacy'),
        icon: Icons.lock_outline_rounded,
        title: 'These details stay on this screen',
        text: "BROKA doesn't save them, send them anywhere or message anyone for you. Never share a PIN, an OTP or a "
            "password, and open $provider yourself rather than from a link someone sends you.",
      );
}

/// A field's name and what this provider needs of it.
class _FieldLabel extends StatelessWidget {
  const _FieldLabel({required this.label, required this.field, required this.requirement});
  final String label;
  final CounterpartyField field;
  final FieldRequirement requirement;

  static const _keys = {
    CounterpartyField.fullName: Key('prep-req-name'),
    CounterpartyField.phone: Key('prep-req-phone'),
    CounterpartyField.email: Key('prep-req-email'),
  };

  @override
  Widget build(BuildContext context) {
    final tone = switch (requirement) {
      FieldRequirement.required => CcTone.brand,
      FieldRequirement.unknown => CcTone.warning,
      _ => CcTone.neutral,
    };
    return Padding(
      padding: const EdgeInsets.only(top: 14, bottom: 7, left: 2),
      // A Wrap, not a Row: at a narrow width or a large text size the badge
      // drops to the next line instead of running off the edge.
      child: MergeSemantics(
        child: Wrap(
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 8,
          runSpacing: 4,
          children: [
            Text(label, style: CcText.caption.copyWith(color: CcColors.ink, fontWeight: FontWeight.w700)),
            CcBadge(key: _keys[field], label: requirement.label, tone: tone, dense: true),
          ],
        ),
      ),
    );
  }
}

/// The country code beside the phone field: Kenya's +254 unless changed.
class _CountryButton extends StatelessWidget {
  const _CountryButton({super.key, required this.country, required this.onChanged});
  final PhoneCountry country;
  final ValueChanged<PhoneCountry> onChanged;

  @override
  Widget build(BuildContext context) => PopupMenuButton<PhoneCountry>(
        tooltip: 'Country code',
        initialValue: country,
        onSelected: onChanged,
        color: CcColors.raised,
        itemBuilder: (_) => [
          for (final c in kPhoneCountries)
            PopupMenuItem(
              value: c,
              child: Text('${c.name} ${c.dialCode}', style: CcText.body.copyWith(color: CcColors.ink)),
            ),
        ],
        child: Container(
          height: 49,
          padding: const EdgeInsets.symmetric(horizontal: 12),
          decoration: BoxDecoration(
            color: CcColors.sunken,
            borderRadius: BorderRadius.circular(CcRadius.md),
            border: Border.all(color: CcColors.hairlineStrong),
          ),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            Text(country.dialCode, style: CcText.bodyStrong.copyWith(color: CcColors.ink)),
            const Icon(Icons.arrow_drop_down_rounded, color: CcColors.inkMuted),
          ]),
        ),
      );
}

class _DetailRow extends StatelessWidget {
  const _DetailRow({required this.label, required this.value, required this.onCopy, required this.copyKey});
  final String label;
  final String value;
  final VoidCallback onCopy;
  final Key copyKey;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(bottom: 6),
        child: Row(children: [
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(label.toUpperCase(), style: CcText.eyebrow.copyWith(color: CcColors.inkMuted)),
              const SizedBox(height: 2),
              Text(value, style: CcText.body.copyWith(color: CcColors.ink, fontSize: 14.5)),
            ]),
          ),
          IconButton(
            key: copyKey,
            tooltip: 'Copy ${label.toLowerCase()}',
            onPressed: onCopy,
            icon: const Icon(Icons.copy_rounded, size: 19, color: CcColors.violetInk),
          ),
        ]),
      );
}
