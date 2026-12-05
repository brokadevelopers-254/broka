// BROKA's escrow explainer: a 1:15 video on how escrow works, opened from
// "How BROKA works" (2026-12-05). The website plays the same file above its
// escrow services (web/src/components/EscrowExplainerVideo.tsx).
//
// THE VIDEO IS NOT IN THE APP. It is played from BROKA's own video host:
// no copy in the assets, no player package, no web view - the address is
// handed to the phone, which opens it in its browser (or whatever app the
// phone uses for web video). Bundling 20 MB for a lesson most people watch
// once would have made every install, update and release APK that much
// bigger (the whole assets/ folder is 8.6 MB); a player package or a web view
// would have brought native code, and a permission surface, into the app for
// one 75-second clip. test/escrow_explainer_test.dart checks that no copy of
// the file is in assets/, and that the tap asks the phone to open it outside
// the app; it adds nothing to pubspec.yaml, and the package is url_launcher,
// already there.
//
// It is a lesson, not a payment: it asks for nothing and moves no money, so it
// opens even while the app hides payments (payments_shown.dart), where the
// rest of this screen takes the escrow topics out. What the video says -
// BROKA does not hold your money; an independent provider does - is what that
// screen says too: BROKA takes no payments.

import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../main.dart';

/// The explainer's address. The same file the website plays; one place to
/// change it here.
const String kEscrowExplainerUrl = 'https://videos.broka.co.ke/education/escrow-explainer.mp4';

/// What the user is told when the phone could not open it.
const String kEscrowExplainerFailed =
    "Couldn't open the video. Check your connection and try again.";

/// Opens the explainer in the phone's browser - never inside the app - and
/// says so on screen when it could not. True when it opened.
///
/// `launchUrl` answers false when nothing could open the address, and throws
/// a PlatformException when the phone refuses outright (no browser, a
/// restricted profile): both end the same way, in a message, never an
/// unhandled error from a tap.
Future<bool> openEscrowExplainer(BuildContext context) async {
  final messenger = ScaffoldMessenger.maybeOf(context);
  var opened = false;
  try {
    opened = await launchUrl(Uri.parse(kEscrowExplainerUrl), mode: LaunchMode.externalApplication);
  } catch (_) {
    opened = false;
  }
  if (!opened) {
    messenger?.showSnackBar(const SnackBar(content: Text(kEscrowExplainerFailed)));
  }
  return opened;
}

/// "Watch escrow explainer": a wide, lit row with a play mark, in escrow
/// green like the rest of the escrow screens (EscrowPill, the escrow topic's
/// border). It says where it goes - the phone's browser - so nobody is
/// surprised to leave the app.
class EscrowExplainerAction extends StatelessWidget {
  const EscrowExplainerAction({super.key});

  static const label = 'Watch escrow explainer';
  static const detail = '1:15 video  ·  opens in your browser';

  @override
  Widget build(BuildContext context) => Semantics(
        button: true,
        label: '$label, 1 minute 15 seconds, opens in your browser',
        // One spoken label for the whole row, not its two lines of text and
        // two icons - which also drops the InkWell's own tap action from what
        // TalkBack sees, so the wrapper carries it. Without this the row is
        // announced as a button that cannot be activated.
        onTap: () => openEscrowExplainer(context),
        excludeSemantics: true,
        child: DecoratedBox(
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(14),
            gradient: LinearGradient(colors: [
              BrokaColors.neonGreen.withOpacity(0.26),
              BrokaColors.bgCard.withOpacity(0.92),
            ]),
            border: Border.all(color: BrokaColors.neonGreen.withOpacity(0.75), width: 1.2),
            boxShadow: [BoxShadow(color: BrokaColors.neonGreen.withOpacity(0.28), blurRadius: 14)],
          ),
          child: Material(
            color: Colors.transparent,
            child: InkWell(
              key: const Key('escrow-explainer-action'),
              borderRadius: BorderRadius.circular(14),
              onTap: () => openEscrowExplainer(context),
              child: const Padding(
                padding: EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                child: Row(children: [
                  Icon(Icons.play_circle_fill_rounded, color: BrokaColors.neonGreen, size: 34),
                  SizedBox(width: 12),
                  Expanded(
                    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Text(label,
                          style: TextStyle(
                              color: BrokaColors.textHigh, fontSize: 14, fontWeight: FontWeight.w800)),
                      SizedBox(height: 2),
                      Text(detail,
                          style: TextStyle(color: BrokaColors.textMid, fontSize: 12, height: 1.3)),
                    ]),
                  ),
                  SizedBox(width: 8),
                  Icon(Icons.open_in_new_rounded, color: BrokaColors.neonGreen, size: 18),
                ]),
              ),
            ),
          ),
        ),
      );
}
