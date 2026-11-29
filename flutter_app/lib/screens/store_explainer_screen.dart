// BROKA — the online store, explained
//
// The screen behind "See how it works".
//
// The recommendation card's job is to earn the tap; this is where the
// argument lives, because someone who opened it has already said they are
// interested. That is the only place a long pitch is fair - but it has to be
// one a person will actually read.
//
// THE LAYOUT (2026-11-29)
// It was a boxed headline, then five paragraphs of 12.5px grey text in five
// identical cards, a "screenshots are coming" placeholder, and the button at
// the very bottom of a long scroll. Someone deciding whether this is worth
// their time got a wall to climb before they could act. Now: one big promise
// (the headline and the shape of the link), one picture of the idea (many
// links into one), four short reasons with a sentence each, three steps
// that show how little it takes, the note about payments where it can be
// seen, and the button pinned to the bottom so it is on screen however far
// down the page has been read.
//
// WHAT THE COPY IS DOING
// It leads with the problem, not the feature. Sellers here are not sitting
// around wishing for "an online store" — they are tired of posting the same
// stock one item at a time and watching a buyer who came for one thing
// leave without seeing the rest. The feature is the answer to that, so the
// answer goes second.
//
// It also does not pretend to be free-of-charge-but. Buyers pay the same
// way as for any listing, and the rating still applies. Saying so plainly
// removes the "what is the catch" reflex that any free upgrade triggers. It
// used to say every sale runs through escrow; none does while BROKA holds
// no payments, and a seller repeating that to buyers is promising a
// protection that isn't there - so nothing on this screen says it (the test
// reads every word for it). "Free" is said only while the launch offer has
// slots left, from the offer the server reports: store plans are paid once
// they are gone, and the old footer said "Free." to everyone.
//
// THE PICTURE
// The before/after is an illustration, not a screenshot of a store: emoji
// tiles, no names, prices or numbers, so it cannot promise a store anything
// a store does not do. A fabricated mock of a screen is the same mistake as
// an invented statistic - it sets an expectation the product then has to
// meet. Real screenshots can replace it when there are some to show.

import 'package:flutter/material.dart';

import '../core/utils/result.dart';
import '../features/launch_offers/data/launch_offers_repository.dart';
import '../features/launch_offers/domain/launch_offers.dart';
import '../features/launch_offers/presentation/launch_offer_widgets.dart';
import '../features/stores/presentation/store_entry.dart';
import '../main.dart';
import '../widgets/constellation_background.dart';
import '../widgets/motion_widgets.dart';

class StoreExplainerScreen extends StatefulWidget {
  const StoreExplainerScreen({super.key, this.animateBackground = true});

  /// False in tests: the constellation animates for ever.
  final bool animateBackground;

  @override
  State<StoreExplainerScreen> createState() => _StoreExplainerScreenState();
}

class _StoreExplainerScreenState extends State<StoreExplainerScreen> {
  LaunchOffer? _storeOffer;

  /// The launch offer has slots left for this person: the only time this
  /// screen says "free".
  bool get _free => _storeOffer?.shouldShow == true;

  @override
  void initState() {
    super.initState();
    // Shown once as the introduction; after this, store buttons go
    // straight to My Store.
    StoreEntry.markExplainerSeen();
    _loadOffer();
  }

  Future<void> _loadOffer() async {
    final result = await launchOffersRepository.offers();
    if (!mounted) return;
    result.fold(
      onSuccess: (offers) => setState(() => _storeOffer = offers.storeFree),
      onFailure: (_, __) {},
    );
  }

  /// Why open one: the icon, the colour it is drawn in, a short title and a
  /// sentence. One sentence each - a reason that needs a paragraph is not
  /// being read.
  static const _reasons = [
    (
      Icons.shopping_basket_rounded,
      BrokaColors.neonPurple,
      'Buyers see the rest',
      'A buyer who came for a charger also sees your cables, phones and cases.',
    ),
    (
      Icons.dashboard_customize_rounded,
      BrokaColors.neonCyan,
      'Run it from one place',
      'Prices, photos and stock for every item in one view, not one listing at a time.',
    ),
    (
      Icons.storefront_rounded,
      BrokaColors.neonPink,
      'Look like a business',
      'Your name, your items, your layout. Not one more classified ad.',
    ),
    (
      Icons.public_rounded,
      BrokaColors.neonBlue,
      'Open it anywhere',
      'Your link opens in any browser, so buyers can look without installing the app.',
    ),
  ];

  static const _steps = [
    ('Name your store', 'Pick a name. That becomes your link.'),
    ('Add the details', 'What you sell, where you are, your photos.'),
    ('Share your link', 'Post it on WhatsApp, Instagram or the sign outside the shop.'),
  ];

  @override
  Widget build(BuildContext context) => Scaffold(
        backgroundColor: BrokaColors.bg,
        appBar: AppBar(
          backgroundColor: BrokaColors.bg.withOpacity(0.55),
          elevation: 0,
          scrolledUnderElevation: 0,
          title: const Text('YOUR ONLINE STORE',
              style: TextStyle(fontSize: 13, letterSpacing: 1.5,
                  fontWeight: FontWeight.w900, color: BrokaColors.textHigh)),
          centerTitle: false,
        ),
        // Pinned, not at the end of the scroll: the decision is made
        // wherever the reading stops.
        bottomNavigationBar: _StickyCta(
          free: _free,
          onTap: () => Navigator.pushReplacementNamed(context, '/store-setup'),
        ),
        body: ConstellationBackground(
          animate: widget.animateBackground,
          child: ListView(
            padding: const EdgeInsets.fromLTRB(20, 8, 20, 28),
            children: [
              FadeSlideIn(index: 0, child: _Hero(free: _free)),
              if (_storeOffer?.shouldShow == true) ...[
                const SizedBox(height: 14),
                FadeSlideIn(
                  index: 1,
                  child: LaunchOfferBanner(offer: _storeOffer!, kind: LaunchOfferKind.store),
                ),
              ],
              const SizedBox(height: 26),
              const FadeSlideIn(index: 2, child: _OneLinkCard()),
              const SizedBox(height: 32),
              const FadeSlideIn(index: 3, child: _Heading('What you get')),
              for (int i = 0; i < _reasons.length; i++)
                FadeSlideIn(index: 4 + i, child: _ReasonTile(_reasons[i])),
              const SizedBox(height: 22),
              const _Heading('Ready in a few minutes'),
              const _Steps(_steps),
              const SizedBox(height: 22),
              const _PaymentsNote(),
              const SizedBox(height: 16),
              const Text(
                'You can change the name, photos and details afterwards; '
                'your link stays the same.',
                textAlign: TextAlign.center,
                style: TextStyle(color: BrokaColors.textMid, fontSize: 13, height: 1.4),
              ),
            ],
          ),
        ),
      );
}

// ── Hero ──────────────────────────────────────────────────────────────────

/// The promise, big, and what the address will look like.
class _Hero extends StatelessWidget {
  const _Hero({required this.free});

  final bool free;

  static const _headline = TextStyle(
      color: BrokaColors.textHigh, fontSize: 34, fontWeight: FontWeight.w900, height: 1.1);

  @override
  Widget build(BuildContext context) => Container(
        clipBehavior: Clip.antiAlias,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(28),
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [
              Color.alphaBlend(BrokaColors.gold.withOpacity(0.30), BrokaColors.bg),
              Color.alphaBlend(BrokaColors.neonBlue.withOpacity(0.16), BrokaColors.bg),
              BrokaColors.bg,
            ],
            stops: const [0.0, 0.55, 1.0],
          ),
          border: Border.all(color: BrokaColors.gold.withOpacity(0.40)),
          boxShadow: [
            BoxShadow(
                color: BrokaColors.gold.withOpacity(0.16),
                blurRadius: 36,
                offset: const Offset(0, 14)),
          ],
        ),
        child: Stack(children: [
          // A violet glow in the corner, behind the headline.
          Positioned(
            right: -70,
            top: -70,
            child: Container(
              width: 240,
              height: 240,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                gradient: RadialGradient(colors: [
                  BrokaColors.gold.withOpacity(0.34),
                  BrokaColors.gold.withOpacity(0.0),
                ]),
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.all(22),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              // Only while the launch offer has slots: the title bar above
              // already says what this page is, so there is no label of its
              // own to repeat it.
              if (free) ...[
                const _Eyebrow(
                    icon: Icons.celebration_rounded,
                    text: 'FREE TO START',
                    color: BrokaColors.success),
                const SizedBox(height: 16),
              ],
              // Scaled down on a narrow phone rather than wrapping mid-phrase.
              Semantics(
                header: true,
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.centerLeft,
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    const Text('Your whole shop,', style: _headline),
                    ShaderMask(
                      blendMode: BlendMode.srcIn,
                      shaderCallback: (rect) => const LinearGradient(
                        colors: BrokaColors.brandGradient,
                      ).createShader(rect),
                      child: Text('behind one link.',
                          style: _headline.copyWith(color: Colors.white)),
                    ),
                  ]),
                ),
              ),
              const SizedBox(height: 14),
              Text(
                'Stop posting one item at a time. Give every buyer one place '
                'to see everything you sell.',
                style: TextStyle(
                    color: BrokaColors.textHigh.withOpacity(0.82),
                    fontSize: 16,
                    height: 1.45),
              ),
              const SizedBox(height: 20),
              const _LinkPill(),
            ]),
          ),
        ]),
      );
}

class _Eyebrow extends StatelessWidget {
  const _Eyebrow({required this.icon, required this.text, required this.color});

  final IconData icon;
  final String text;
  final Color color;

  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
        decoration: BoxDecoration(
          color: color.withOpacity(0.14),
          borderRadius: BorderRadius.circular(20),
          border: Border.all(color: color.withOpacity(0.40)),
        ),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          Icon(icon, size: 14, color: color),
          const SizedBox(width: 5),
          Text(text,
              style: TextStyle(
                  color: color, fontSize: 11.5, fontWeight: FontWeight.w900, letterSpacing: 1.1)),
        ]),
      );
}

/// The shape of the address. Showing it does more than describing it - the
/// seller can picture their own name in it.
class _LinkPill extends StatelessWidget {
  const _LinkPill();

  @override
  Widget build(BuildContext context) => Semantics(
        label: 'Your store address will look like broka.co.ke/store/yourname',
        excludeSemantics: true,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 13),
          decoration: BoxDecoration(
            color: Colors.black.withOpacity(0.38),
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: BrokaColors.gold.withOpacity(0.35)),
          ),
          child: const Row(children: [
            Icon(Icons.link_rounded, size: 20, color: BrokaColors.gold),
            SizedBox(width: 10),
            Expanded(
              child: FittedBox(
                fit: BoxFit.scaleDown,
                alignment: Alignment.centerLeft,
                child: Text.rich(
                  TextSpan(children: [
                    TextSpan(
                        text: 'broka.co.ke/store/',
                        style: TextStyle(color: BrokaColors.textMid)),
                    TextSpan(
                        text: 'yourname',
                        style: TextStyle(
                            color: BrokaColors.gold, fontWeight: FontWeight.w800)),
                  ]),
                  maxLines: 1,
                  style: TextStyle(fontSize: 15.5, fontFamily: 'monospace'),
                ),
              ),
            ),
          ]),
        ),
      );
}

// ── The picture ───────────────────────────────────────────────────────────

class _Heading extends StatelessWidget {
  const _Heading(this.text);

  final String text;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(bottom: 14),
        child: Semantics(
          header: true,
          child: Text(text,
              style: const TextStyle(
                  color: BrokaColors.textHigh, fontSize: 21, fontWeight: FontWeight.w900)),
        ),
      );
}

/// "One link instead of twenty", drawn: on the left each item is its own
/// scattered island with its own link; on the right the same items sit in
/// one shop behind one. See the note at the top about why it is a drawing.
class _OneLinkCard extends StatelessWidget {
  const _OneLinkCard();

  static const _items = ['📱', '🎧', '👟', '👗', '⌚', '🔌'];

  /// Where each scattered tile sits, and how far it is knocked askew.
  static const _spots = [
    (Alignment(-0.95, -0.85), -0.12),
    (Alignment(0.20, -1.0), 0.10),
    (Alignment(1.0, -0.15), -0.08),
    (Alignment(-0.30, 0.05), 0.14),
    (Alignment(-0.90, 1.0), 0.06),
    (Alignment(0.60, 0.95), -0.14),
  ];

  @override
  Widget build(BuildContext context) => Semantics(
        label: 'Today every item you post has its own link. '
            'With a store, one link opens everything you sell.',
        child: ExcludeSemantics(
          child: Container(
            padding: const EdgeInsets.all(18),
            decoration: BoxDecoration(
              color: BrokaColors.bgCard.withOpacity(0.72),
              borderRadius: BorderRadius.circular(24),
              border: Border.all(color: Colors.white.withOpacity(0.08)),
            ),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              const Text('One link instead of twenty',
                  style: TextStyle(
                      color: BrokaColors.textHigh, fontSize: 19, fontWeight: FontWeight.w900)),
              const SizedBox(height: 6),
              const Text(
                'Every item you post is its own island. A store puts them all '
                'behind one address you can share anywhere.',
                style: TextStyle(color: BrokaColors.textMid, fontSize: 14, height: 1.45),
              ),
              const SizedBox(height: 18),
              Row(crossAxisAlignment: CrossAxisAlignment.center, children: [
                Expanded(child: _scatter()),
                const Padding(
                  padding: EdgeInsets.symmetric(horizontal: 8),
                  child: Icon(Icons.arrow_forward_rounded, color: BrokaColors.gold, size: 26),
                ),
                Expanded(child: _miniShop()),
              ]),
              const SizedBox(height: 14),
              const Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Expanded(
                    child: _Caption(
                        title: 'Today',
                        sub: 'One link per item',
                        color: BrokaColors.textMid)),
                SizedBox(width: 42),
                Expanded(
                    child: _Caption(
                        title: 'With a store',
                        sub: 'One link for it all',
                        color: BrokaColors.gold)),
              ]),
            ]),
          ),
        ),
      );

  Widget _scatter() => AspectRatio(
        aspectRatio: 1.0,
        child: LayoutBuilder(builder: (context, c) {
          final tile = (c.maxWidth * 0.31).clamp(30.0, 46.0);
          return Stack(children: [
            for (var i = 0; i < _items.length; i++)
              Align(
                alignment: _spots[i].$1,
                child: Transform.rotate(
                  angle: _spots[i].$2,
                  child: _EmojiTile(_items[i], size: tile, muted: true),
                ),
              ),
          ]);
        }),
      );

  Widget _miniShop() => AspectRatio(
        aspectRatio: 1.0,
        child: Container(
          // The gradient edge: a gradient box with the card laid inside it.
          padding: const EdgeInsets.all(1.6),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(20),
            gradient: const LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: [BrokaColors.gold, BrokaColors.neonBlue],
            ),
            boxShadow: [
              BoxShadow(color: BrokaColors.gold.withOpacity(0.28), blurRadius: 20),
            ],
          ),
          child: Container(
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: Color.alphaBlend(BrokaColors.gold.withOpacity(0.10), BrokaColors.bgMid),
              borderRadius: BorderRadius.circular(18.4),
            ),
            child: LayoutBuilder(builder: (context, c) {
              const gap = 6.0;
              final tile = ((c.maxWidth - gap * 2) / 3).clamp(20.0, 46.0);
              Widget row(int from) => Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      for (var i = from; i < from + 3; i++) _EmojiTile(_items[i], size: tile),
                    ],
                  );
              return Column(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  // The shop's sign: a shop front and the one link.
                  Row(children: [
                    const Icon(Icons.storefront_rounded, size: 18, color: BrokaColors.gold),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Container(
                        height: 7,
                        decoration: BoxDecoration(
                          color: Colors.white.withOpacity(0.22),
                          borderRadius: BorderRadius.circular(4),
                        ),
                      ),
                    ),
                  ]),
                  row(0),
                  row(3),
                ],
              );
            }),
          ),
        ),
      );
}

class _Caption extends StatelessWidget {
  const _Caption({required this.title, required this.sub, required this.color});

  final String title;
  final String sub;
  final Color color;

  @override
  Widget build(BuildContext context) =>
      Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(title,
            style: TextStyle(color: color, fontSize: 14, fontWeight: FontWeight.w800)),
        const SizedBox(height: 2),
        Text(sub, style: const TextStyle(color: BrokaColors.textMid, fontSize: 13)),
      ]);
}

/// One item as a small square. [muted] ones belong to the scattered side:
/// dimmer, each with its own small link, as every listing has today.
class _EmojiTile extends StatelessWidget {
  const _EmojiTile(this.emoji, {required this.size, this.muted = false});

  final String emoji;
  final double size;
  final bool muted;

  @override
  Widget build(BuildContext context) => SizedBox(
        width: size,
        height: size,
        child: Stack(clipBehavior: Clip.none, children: [
          Container(
            width: size,
            height: size,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: muted ? BrokaColors.bgCard : Colors.white.withOpacity(0.07),
              borderRadius: BorderRadius.circular(size * 0.3),
              border: Border.all(
                  color: muted ? BrokaColors.border : Colors.white.withOpacity(0.14)),
            ),
            child: Opacity(
              opacity: muted ? 0.62 : 1,
              child: Text(emoji, style: TextStyle(fontSize: size * 0.5)),
            ),
          ),
          if (muted)
            Positioned(
              top: -5,
              right: -5,
              child: Container(
                width: 17,
                height: 17,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: BrokaColors.bgMid,
                  border: Border.all(color: BrokaColors.textMid.withOpacity(0.6)),
                ),
                child: const Icon(Icons.link_rounded, size: 10, color: BrokaColors.textMid),
              ),
            ),
        ]),
      );
}

// ── Reasons ───────────────────────────────────────────────────────────────

/// One reason, as a card tinted in its own colour: a big icon, a title that
/// can be read at a glance, and one sentence.
class _ReasonTile extends StatelessWidget {
  const _ReasonTile(this.reason);

  final (IconData, Color, String, String) reason;

  @override
  Widget build(BuildContext context) {
    final (icon, color, title, body) = reason;
    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [color.withOpacity(0.15), BrokaColors.bgCard.withOpacity(0.72)],
        ),
        borderRadius: BorderRadius.circular(22),
        border: Border.all(color: color.withOpacity(0.28)),
      ),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Container(
          width: 52,
          height: 52,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(16),
            gradient: LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: [color, Color.lerp(color, BrokaColors.bg, 0.35)!],
            ),
            boxShadow: [
              BoxShadow(color: color.withOpacity(0.35), blurRadius: 14, offset: const Offset(0, 4)),
            ],
          ),
          child: Icon(icon, size: 26, color: Colors.white),
        ),
        const SizedBox(width: 14),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(title,
                style: const TextStyle(
                    color: BrokaColors.textHigh,
                    fontSize: 17,
                    fontWeight: FontWeight.w800,
                    height: 1.2)),
            const SizedBox(height: 5),
            Text(body,
                style: TextStyle(
                    color: BrokaColors.textHigh.withOpacity(0.74), fontSize: 14.5, height: 1.45)),
          ]),
        ),
      ]),
    );
  }
}

// ── Steps ─────────────────────────────────────────────────────────────────

/// How little it takes: numbered, joined by a line down the side.
class _Steps extends StatelessWidget {
  const _Steps(this.steps);

  final List<(String, String)> steps;

  @override
  Widget build(BuildContext context) => Column(children: [
        for (var i = 0; i < steps.length; i++)
          IntrinsicHeight(
            child: Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              SizedBox(
                width: 40,
                child: Column(children: [
                  Container(
                    width: 38,
                    height: 38,
                    alignment: Alignment.center,
                    decoration: const BoxDecoration(
                      shape: BoxShape.circle,
                      gradient: LinearGradient(
                        begin: Alignment.topLeft,
                        end: Alignment.bottomRight,
                        colors: [BrokaColors.gold, BrokaColors.neonBlue],
                      ),
                    ),
                    child: Text('${i + 1}',
                        style: const TextStyle(
                            color: Colors.white, fontSize: 17, fontWeight: FontWeight.w900)),
                  ),
                  if (i < steps.length - 1)
                    Expanded(
                      child: Container(
                        width: 2,
                        margin: const EdgeInsets.symmetric(vertical: 4),
                        color: BrokaColors.gold.withOpacity(0.28),
                      ),
                    ),
                ]),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Padding(
                  padding: EdgeInsets.only(top: 2, bottom: i < steps.length - 1 ? 20 : 0),
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text(steps[i].$1,
                        style: const TextStyle(
                            color: BrokaColors.textHigh,
                            fontSize: 16.5,
                            fontWeight: FontWeight.w800)),
                    const SizedBox(height: 3),
                    Text(steps[i].$2,
                        style: const TextStyle(
                            color: BrokaColors.textMid, fontSize: 14.5, height: 1.4)),
                  ]),
                ),
              ),
            ]),
          ),
      ]);
}

// ── Payments ──────────────────────────────────────────────────────────────

/// What a store does not change - said plainly, where it can be seen, since
/// a seller repeating a promise BROKA does not make to their buyers is worse
/// than a pitch that stops a line short.
class _PaymentsNote extends StatelessWidget {
  const _PaymentsNote();

  @override
  Widget build(BuildContext context) => Container(
        key: const Key('store-explainer-payments-note'),
        padding: const EdgeInsets.all(16),
        decoration: BoxDecoration(
          color: BrokaColors.bgCard.withOpacity(0.55),
          borderRadius: BorderRadius.circular(20),
          border: Border.all(color: Colors.white.withOpacity(0.09)),
        ),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Icon(Icons.verified_rounded, size: 24, color: BrokaColors.gold),
          const SizedBox(width: 12),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              const Text('Your record stays the same',
                  style: TextStyle(
                      color: BrokaColors.textHigh, fontSize: 16, fontWeight: FontWeight.w800)),
              const SizedBox(height: 5),
              Text(
                'Your rating, completion rate and ranking work exactly as they do '
                "now. Buyers pay you directly, as for any listing, and BROKA doesn't "
                'hold payments for now. A store changes how buyers find you, not how '
                'you get paid.',
                style: TextStyle(
                    color: BrokaColors.textHigh.withOpacity(0.74), fontSize: 14, height: 1.45),
              ),
            ]),
          ),
        ]),
      );
}

// ── The button ────────────────────────────────────────────────────────────

/// The way in, pinned under the page. [free] is said only while the launch
/// offer has slots left.
class _StickyCta extends StatelessWidget {
  const _StickyCta({required this.free, required this.onTap});

  final bool free;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => DecoratedBox(
        decoration: BoxDecoration(
          color: BrokaColors.bg.withOpacity(0.96),
          border: Border(top: BorderSide(color: Colors.white.withOpacity(0.07))),
        ),
        child: SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 12, 20, 12),
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              Semantics(
                button: true,
                label: 'Set up my store',
                excludeSemantics: true,
                child: PressableScale(
                  onTap: onTap,
                  child: Container(
                    height: 56,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      gradient: const LinearGradient(
                          colors: [BrokaColors.gold, BrokaColors.neonBlue]),
                      borderRadius: BorderRadius.circular(18),
                      boxShadow: [
                        BoxShadow(
                            color: BrokaColors.gold.withOpacity(0.38),
                            blurRadius: 20,
                            offset: const Offset(0, 6)),
                      ],
                    ),
                    child: const Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                      Icon(Icons.storefront_rounded, color: Colors.white, size: 21),
                      SizedBox(width: 10),
                      Flexible(
                        child: Text('Set up my store',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                                color: Colors.white, fontSize: 16.5, fontWeight: FontWeight.w900)),
                      ),
                      SizedBox(width: 10),
                      Icon(Icons.arrow_forward_rounded, color: Colors.white, size: 20),
                    ]),
                  ),
                ),
              ),
              const SizedBox(height: 8),
              Text(free ? 'Free to start · takes a few minutes' : 'Takes a few minutes',
                  key: const Key('store-explainer-cta-note'),
                  textAlign: TextAlign.center,
                  style: const TextStyle(color: BrokaColors.textMid, fontSize: 12.5)),
            ]),
          ),
        ),
      );
}
