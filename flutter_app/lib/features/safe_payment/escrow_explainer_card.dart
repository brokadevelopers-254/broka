// BROKA's escrow explainer as a card (2026-12-05): a large 16:9 preview of the
// 1:15 video with a play button and its length, wherever a buyer is about to
// decide how to pay - Home, a product, the store cart, How BROKA works.
//
// It replaces a small neon row ("Watch escrow explainer") that opened the
// video in the phone's browser. A row is easy to scroll past and a browser is
// somewhere else; the card is as wide as the screen's column, shows what the
// video is, and plays in the app (escrow_explainer_player.dart).
//
// THE CARD COSTS A PICTURE, NOT A VIDEO. It draws the preview from BROKA's
// video host through BrokaImage (cached on the phone's disk, 404s remembered)
// and creates no player: nothing of the 19.8 MB video is requested, and no
// decoder or audio focus is held, until the card is tapped. Without the
// picture - it is its own object on the host, and may not be uploaded yet, or
// the phone may be offline - the card draws its own gradient and keeps its
// play button, and a tap still plays.
//
// It is a lesson, not a payment: it shows in both builds, and while payments
// are hidden (payments_shown.dart) too. Nothing here reads that flag, and
// nothing here leads to a payment - the words on it promise nothing. They are
// "before you pay anyone", not a claim about what BROKA or anyone else holds.

import 'package:flutter/material.dart';

import '../../main.dart';
import '../../widgets/broka_image.dart';
import 'escrow_explainer_media.dart';
import 'escrow_explainer_player.dart';

class EscrowExplainerCard extends StatelessWidget {
  const EscrowExplainerCard({
    super.key,
    this.margin = EdgeInsets.zero,
    this.title = 'How escrow works',
    this.note = 'A $kEscrowExplainerLength video from BROKA. Watch it before you pay anyone.',
  });

  /// Space around the card, from the screen that places it.
  final EdgeInsetsGeometry margin;

  final String title;
  final String note;

  static const double _radius = 18;

  @override
  Widget build(BuildContext context) => Padding(
        padding: margin,
        child: Semantics(
          button: true,
          label: 'Play the escrow explainer video, $kEscrowExplainerLengthSpoken',
          // One spoken label for the whole card, which also drops the
          // InkWell's own tap action from what TalkBack sees: the wrapper
          // carries it, or the card is announced as a button nothing can press.
          onTap: () => openEscrowExplainer(context),
          excludeSemantics: true,
          child: DecoratedBox(
            key: const Key('escrow-explainer-card'),
            decoration: BoxDecoration(
              color: BrokaColors.bgCard,
              borderRadius: BorderRadius.circular(_radius),
              border: Border.all(color: BrokaColors.neonGreen.withOpacity(0.6), width: 1.2),
              boxShadow: [
                BoxShadow(color: BrokaColors.neonGreen.withOpacity(0.22), blurRadius: 18),
                BoxShadow(color: BrokaColors.neonPurple.withOpacity(0.18), blurRadius: 26, offset: const Offset(0, 8)),
              ],
            ),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(_radius - 1),
              child: Material(
                color: Colors.transparent,
                child: InkWell(
                  onTap: () => openEscrowExplainer(context),
                  child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                    const AspectRatio(
                      key: Key('escrow-explainer-preview'),
                      aspectRatio: 16 / 9,
                      child: _Preview(),
                    ),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(14, 12, 14, 14),
                      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        const Text('BEFORE YOU PAY',
                            style: TextStyle(
                                color: BrokaColors.neonGreen,
                                fontSize: 10.5,
                                fontWeight: FontWeight.w800,
                                letterSpacing: 1.2)),
                        const SizedBox(height: 4),
                        Text(title,
                            style: const TextStyle(
                                color: BrokaColors.textHigh, fontSize: 16.5, fontWeight: FontWeight.w800)),
                        const SizedBox(height: 3),
                        Text(note,
                            style: const TextStyle(color: BrokaColors.textMid, fontSize: 12.5, height: 1.4)),
                      ]),
                    ),
                  ]),
                ),
              ),
            ),
          ),
        ),
      );
}

/// The picture, its scrim, the play button and the length badge, in a 16:9
/// frame. `contain`, not `cover`: the captions are part of the video's
/// picture, and a crop would cut words off them.
class _Preview extends StatelessWidget {
  const _Preview();

  @override
  Widget build(BuildContext context) => Stack(fit: StackFit.expand, children: [
        const BrokaImage(kEscrowExplainerThumbnailUrl, fit: BoxFit.contain, placeholder: _Backdrop()),
        // A little weight at the foot, so the length badge reads on any frame.
        DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.center,
              end: Alignment.bottomCenter,
              colors: [Colors.transparent, Colors.black.withOpacity(0.42)],
            ),
          ),
        ),
        Center(
          child: Container(
            key: const Key('escrow-explainer-play'),
            width: 68,
            height: 68,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: Colors.black.withOpacity(0.5),
              border: Border.all(color: BrokaColors.neonGreen.withOpacity(0.9), width: 1.6),
              boxShadow: [
                BoxShadow(color: BrokaColors.neonGreen.withOpacity(0.5), blurRadius: 26, spreadRadius: 2),
              ],
            ),
            child: const Icon(Icons.play_arrow_rounded, color: Colors.white, size: 44),
          ),
        ),
        Positioned(
          right: 10,
          bottom: 10,
          child: Container(
            key: const Key('escrow-explainer-length'),
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
            decoration: BoxDecoration(
              color: Colors.black.withOpacity(0.78),
              borderRadius: BorderRadius.circular(7),
              border: Border.all(color: Colors.white.withOpacity(0.18)),
            ),
            child: const Text(kEscrowExplainerLength,
                style: TextStyle(color: Colors.white, fontSize: 12, fontWeight: FontWeight.w700, letterSpacing: 0.4)),
          ),
        ),
      ]);
}

/// Behind the picture while it loads, and instead of it when it can't:
/// BROKA's violet, blue and cyan on the dark, with the shield the video is
/// about. The card is still a card, and still plays.
class _Backdrop extends StatelessWidget {
  const _Backdrop();

  @override
  Widget build(BuildContext context) => DecoratedBox(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [
              BrokaColors.neonPurple.withOpacity(0.55),
              BrokaColors.bg,
              BrokaColors.neonCyan.withOpacity(0.35),
            ],
          ),
        ),
        child: Align(
          alignment: const Alignment(0, -0.55),
          child: Icon(Icons.shield_rounded, size: 52, color: Colors.white.withOpacity(0.14)),
        ),
      );
}
