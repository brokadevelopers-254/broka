// Opening an external escrow provider's own website directly.
//
// This is deliberately separate from deal preparation: pressing "Open site"
// (or "Visit provider website instead") launches the configured official URL
// in an external browser and creates NO deal and NO preparation record.
// The URL is still checked against the provider's own canonical domain
// first (https, exact host or www.), and only launched externally.
import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../provider_directory.dart' show isOfficialUrl;

Future<bool> launchExternalEscrowSite(
  BuildContext context, {
  required String websiteUrl,
  required String domain,
  required String providerName,
  Future<bool> Function(Uri uri)? openUrl,
}) async {
  final cleanDomain = domain.trim().toLowerCase().replaceFirst('www.', '');
  final cleanUrl = websiteUrl.trim();
  if (cleanUrl.isEmpty ||
      cleanDomain.isEmpty ||
      !isOfficialUrl(cleanUrl, cleanDomain)) {
    if (context.mounted) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(content: Text(
            "$providerName's official website isn't available right now, so nothing was opened.")),
      );
    }
    return false;
  }

  final uri = Uri.parse(cleanUrl);
  var opened = false;
  try {
    opened = openUrl != null
        ? await openUrl(uri)
        : await launchUrl(uri, mode: LaunchMode.externalApplication);
  } catch (_) {
    opened = false;
  }
  if (!opened && context.mounted) {
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(content: Text(
          "Couldn't open $providerName's site. Open $cleanDomain in your browser yourself.")),
    );
  }
  return opened;
}
