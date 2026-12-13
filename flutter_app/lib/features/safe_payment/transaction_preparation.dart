// Transaction preparation: the step between "I want to use this escrow
// provider" and its own website.
//
// EVERY WAY OF OPENING A PROVIDER COMES THROUGH HERE. The escrow services
// screen, the comparison, a provider's detail page, the safe-payment sheet and
// Zeno's "Open <provider>" link all end in openProviderWithPreparation (or
// openProviderFromLink for Zeno's). Nothing launches a provider's address on
// its own any more: the screen it opens
// (transaction_preparation_screen.dart) has the only call that does, behind
// the person's "Continue to provider", and re-checks the address first.
//
// WHAT THIS DOES NOT DO. BROKA takes no payment, holds no escrow money and
// moves none. This step helps a person gather what the provider will ask them
// for (the other party's name, phone and email); it opens the provider's own
// website and stops. The details never go to BROKA's servers, are not saved,
// and are not logged. Nothing is sent to the other person unless the person
// presses send in their own messaging app.
//
// WHAT MAY BE OPENED. Only an https address on the provider's own canonical
// domain (isOfficialUrl, the same rule as the server's links.official_url),
// for a provider the directory lists. A mismatch of id, address and domain
// opens nothing, and says why.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../core/utils/result.dart';
import '../stores/data/creative_share.dart';
import 'contact_picker.dart';
import 'counterparty_details.dart';
import 'provider_directory.dart';
import 'provider_directory_repository.dart';
import 'transaction_preparation_screen.dart';

/// A provider about to be opened, with what the preparation step shows about it.
class ProviderTarget {
  const ProviderTarget({
    required this.id,
    required this.name,
    required this.domain,
    required this.websiteUrl,
    this.requirements = SetupRequirements.undocumented,
    this.registrationRequired,
    this.reviewLabel = '',
    this.caveats = const [],
  });

  final String id;
  final String name;

  /// The provider's canonical domain: the only one [websiteUrl] may be on.
  final String domain;
  final String websiteUrl;
  final SetupRequirements requirements;

  /// conditions.registration_required; null when not documented or not known here.
  final bool? registrationRequired;

  /// "Under review: not yet verified by Broka" and the like, as the server words it.
  final String reviewLabel;

  /// What to be careful of before opening it: another site with a similar name.
  final List<String> caveats;

  /// From the comparison's own record. [url] is the address to open when it
  /// is not the provider's website (it is still checked against the domain).
  factory ProviderTarget.fromListing(EscrowListing provider, {String? url}) => ProviderTarget(
        id: provider.id,
        name: provider.name,
        domain: provider.domain,
        websiteUrl: url ?? provider.websiteUrl,
        requirements: provider.setup,
        registrationRequired: provider.registrationRequired,
        reviewLabel: provider.reviewLabel,
        caveats: [for (final c in provider.notToBeConfusedWith) c.text],
      );

  /// Whether the address to open is https, on exactly this provider's domain
  /// (or www. in front of it), with nothing hidden in it.
  bool get hasOfficialAddress => isOfficialUrl(websiteUrl, domain);

  /// The site as a person types it: "kenyaescrow.com".
  String get site => websiteUrl.replaceFirst(RegExp(r'^https?://(www\.)?'), '').replaceFirst(RegExp(r'/$'), '');

  String get registrationLine => requirements.registrationSummary(registrationRequired: registrationRequired);
}

/// The phone's own abilities, each replaceable in a test. The defaults are the
/// real ones: the external browser, the system share sheet, the clipboard and
/// the system contact picker.
class PreparationServices {
  const PreparationServices({this.openUrl, this.share, this.copy, this.contactPicker});

  /// Opens [Uri] outside BROKA. Returns whether something opened.
  final Future<bool> Function(Uri uri)? openUrl;

  /// The system share sheet. Never sends anything by itself: the person
  /// chooses an app and a recipient and presses send there.
  final CreativeShare? share;

  /// Puts text on the clipboard.
  final Future<void> Function(String text)? copy;

  /// Choosing the other person from contacts. Optional: nothing else depends on it.
  final ContactPicker? contactPicker;

  Future<bool> launch(Uri uri) => (openUrl ?? _launchExternally)(uri);

  static Future<bool> _launchExternally(Uri uri) => launchUrl(uri, mode: LaunchMode.externalApplication);
}

/// Opens the preparation step for [target], and the provider from it.
///
/// Refuses - with a message, and without opening anything - a target whose
/// address is not on its own domain: the second lock on the way out, after
/// the one that dropped such a provider when the list was read.
Future<void> openProviderWithPreparation(
  BuildContext context,
  ProviderTarget target, {
  TransactionRole? role,
  PreparationServices services = const PreparationServices(),
}) async {
  if (!target.hasOfficialAddress) {
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(content: Text("That address is not ${target.name}'s own website, so it was not opened.")),
    );
    return;
  }
  await Navigator.of(context).push(MaterialPageRoute<void>(
    // Named for the provider - only its id, nothing typed here: Zeno's
    // "Open <provider>" finds it in front and does not stack a second one
    // on it (zeno_text_chat.dart).
    settings: RouteSettings(name: preparationRouteFor(target.id)),
    builder: (_) => TransactionPreparationScreen(target: target, initialRole: role, services: services),
  ));
}

/// The route the preparation step for provider [id] is pushed on.
String preparationRouteFor(String id) => '/prepare-deal/$id';

/// Zeno's "Open <provider>" link: finds the provider the link names in the
/// directory and opens its preparation step - or refuses.
///
/// The link is not trusted for the address it carries. It names a provider
/// (providerId), the side the person is on (role), an address and a canonical
/// domain; all of them must agree with the directory before anything opens:
///
///   * providerId must be a listed provider,
///   * the directory's canonical domain for it must be the one the link names
///     (when it names one),
///   * and the link's address must be on that domain.
///
/// What opens is the directory's own website for the provider, never a
/// different path from the message. A link with no providerId (an older
/// server's) is matched by its address against the directory's domains, and
/// is refused if none matches.
///
/// The directory is the app's saved or fresh copy of GET /escrow-providers. If
/// it cannot be read there is nothing to check the link against, so nothing
/// opens.
Future<void> openProviderFromLink(
  BuildContext context, {
  required Uri url,
  String? providerId,
  String? canonicalDomain,
  TransactionRole? role,
  ProviderDirectoryRepository? repository,
  PreparationServices services = const PreparationServices(),
}) async {
  final messenger = ScaffoldMessenger.maybeOf(context);
  void say(String text) => messenger?.showSnackBar(SnackBar(content: Text(text)));

  final result = await (repository ?? providerDirectoryRepository).fetch();
  if (!context.mounted) return;
  final directory = switch (result) {
    Success(:final data) => data,
    Failure() => null,
  };
  if (directory == null) {
    say("Couldn't confirm that provider's official website just now, so it was not opened. "
        'Check your connection and try again.');
    return;
  }

  final address = url.toString();
  EscrowListing? provider;
  if (providerId != null && providerId.isNotEmpty) {
    provider = directory.byId(providerId);
  } else {
    for (final candidate in directory.providers) {
      if (isOfficialUrl(address, candidate.domain)) {
        provider = candidate;
        break;
      }
    }
  }
  if (provider == null) {
    say("That provider isn't on Broka's list, so it was not opened.");
    return;
  }
  final named = canonicalDomain?.trim().toLowerCase();
  if ((named != null && named.isNotEmpty && named != provider.domain.toLowerCase()) ||
      !isOfficialUrl(address, provider.domain)) {
    say("That link doesn't match ${provider.name}'s official website, so it was not opened.");
    return;
  }
  await openProviderWithPreparation(
    context,
    ProviderTarget.fromListing(provider),
    role: role,
    services: services,
  );
}
