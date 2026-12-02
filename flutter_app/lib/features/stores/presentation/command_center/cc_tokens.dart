// BROKA — the store command centre's design tokens.
//
// My Store's five destinations (Overview, Products, Marketing, Orders,
// Settings) used to style themselves: each file had its own `_card`, its
// own section label and its own idea of a chip, so a panel on Products and
// a panel on Orders were cousins rather than the same panel. These are the
// only values the redesigned screens use. "Cc" is the command centre, the
// way main.dart's `Dm` widgets are its "Dark Matter" ones.
//
// Every surface, edge and glow is one the rest of the app already wears
// (BrokaColors, and the Seller Dashboard's store card as the model): the
// card navy with BrokaColors.border, violet light on the panel that leads,
// the violet-to-blue gradient on what is selected. The first version had
// its own bluer panels, white hairlines and a hero lit in the store's
// category colour (cyan for Electronics), and it read as a different app
// beside the Seller Dashboard. Three additions the old screens lacked:
//   * text inks that keep 4.5:1 on every surface here. BrokaColors.gold is
//     4.2:1 on a card and danger 3.9:1 on a tile, so neither is used for
//     small text; their `...Ink` partners are;
//   * tabular figures for every number, so a count that changes does not
//     make its row jitter;
//   * one motion switch (CcMotionScope) that turns ambient loops off in
//     widget tests, where a pulse that never ends would hang pumpAndSettle,
//     and under the OS reduce-motion setting.
import 'package:flutter/material.dart';

import '../../../../main.dart' show BrokaColors;
import '../../../../theme/motion.dart';

/// Colours. Surfaces first, then inks (text), then accents.
abstract final class CcColors {
  // ── Surfaces ─────────────────────────────────────────────────────────────
  static const canvas = BrokaColors.bg;

  /// A panel: the app's card (BrokaColors.cardGradColors) at 94%, as the
  /// Seller Dashboard's store card is - opaque enough that the moving stars
  /// never run behind words someone has to read.
  static const panelTop = Color(0xF0111D35);
  static const panelBottom = Color(0xF00A1220);

  /// A control on the page or in a panel: a chip, a secondary button, the
  /// segmented track (the card at 86%, the dashboard's tab switcher).
  static const raised = Color(0xDB111D35);

  /// A tile inside a panel - a KPI, the open switch: a well darker than the
  /// panel (the canvas at 55%), as the store card's figures sit.
  static const well = Color(0x8C03040A);

  /// A text field (the app's input fill).
  static const sunken = Color(0xCC111D35);

  /// The navigation bar (BrokaColors.bgMid, the app's bottom bar).
  static const chrome = Color(0xF5070B16);

  /// Edges: the app's own border, and a brighter one for a raised control.
  static const hairline = BrokaColors.border;
  static const hairlineStrong = Color(0xFF2A3B5E);

  // ── Inks: contrast measured on panelTop/raised ──────────────────────────
  /// Headings and values: 13:1.
  static const ink = BrokaColors.textHigh;

  /// Body copy: 8.5:1. Brighter than textMid, for sentences.
  static const inkSoft = Color(0xFFA7B4D4);

  /// Labels and captions: 6.4:1 (BrokaColors.textMid).
  static const inkMuted = BrokaColors.textMid;

  /// The quietest text allowed: 5.3:1 on a panel, 4.5:1 on a tile.
  static const inkFaint = Color(0xFF7D8DB3);

  // ── Accents and their text-safe inks ────────────────────────────────────
  static const violet = BrokaColors.neonPurple;
  static const violetInk = Color(0xFFB69CFF);
  static const blue = BrokaColors.neonBlue;
  static const blueInk = Color(0xFF60A5FA);
  static const cyan = BrokaColors.neonCyan;
  static const pink = BrokaColors.neonPink;
  static const success = BrokaColors.success;
  static const successInk = Color(0xFF34D399);
  static const warning = BrokaColors.warning;
  static const warningInk = Color(0xFFFBBF24);
  static const danger = BrokaColors.danger;
  static const dangerInk = Color(0xFFF87171);

  /// Prices: the web storefront's price colour, 7:1 on a card.
  static const price = violetInk;
}

/// What a badge, a chip or an action is about. Every coloured thing on
/// these screens takes one of these instead of picking a colour.
enum CcTone {
  neutral,
  brand,
  info,
  success,
  warning,
  danger;

  /// The accent itself: dots, bars, fills and borders.
  Color get color => switch (this) {
        CcTone.neutral => CcColors.inkMuted,
        CcTone.brand => CcColors.violet,
        // Blue, BROKA's second colour, not cyan: cyan across a screen read
        // as teal beside the app's violet and blue.
        CcTone.info => CcColors.blue,
        CcTone.success => CcColors.success,
        CcTone.warning => CcColors.warning,
        CcTone.danger => CcColors.danger,
      };

  /// Text in this tone, readable on a panel.
  Color get ink => switch (this) {
        CcTone.neutral => CcColors.inkSoft,
        CcTone.brand => CcColors.violetInk,
        CcTone.info => CcColors.blueInk,
        CcTone.success => CcColors.successInk,
        CcTone.warning => CcColors.warningInk,
        CcTone.danger => CcColors.dangerInk,
      };

  Color fill([double strength = 1]) => color.withOpacity(0.14 * strength);
  Color border([double strength = 1]) => color.withOpacity(0.42 * strength);
}

/// The type scale, in the app's face. The theme asks for Georgia, which an
/// Android phone aliases to its serif (Noto Serif, regular and bold), so
/// tracking stays near zero: the tight spacing a sans takes crowds a serif.
/// Sizes are logical px.
abstract final class CcText {
  static const _tabular = [FontFeature.tabularFigures()];

  /// The hero figure of a panel.
  static const display = TextStyle(
      color: CcColors.ink, fontSize: 34, height: 1.0, fontWeight: FontWeight.w800,
      letterSpacing: -0.4, fontFeatures: _tabular);

  /// A KPI's value.
  static const metric = TextStyle(
      color: CcColors.ink, fontSize: 22, height: 1.05, fontWeight: FontWeight.w800,
      letterSpacing: -0.1, fontFeatures: _tabular);
  static const metricSmall = TextStyle(
      color: CcColors.ink, fontSize: 18, height: 1.1, fontWeight: FontWeight.w800,
      fontFeatures: _tabular);

  /// The store's name.
  static const headline = TextStyle(
      color: CcColors.ink, fontSize: 21, height: 1.15, fontWeight: FontWeight.w800);

  /// A panel's title.
  static const title = TextStyle(
      color: CcColors.ink, fontSize: 16, height: 1.25, fontWeight: FontWeight.w700);
  static const titleSmall = TextStyle(
      color: CcColors.ink, fontSize: 14.5, height: 1.3, fontWeight: FontWeight.w700);

  static const body = TextStyle(color: CcColors.inkSoft, fontSize: 13.5, height: 1.45);
  static const bodyStrong = TextStyle(
      color: CcColors.ink, fontSize: 13.5, height: 1.4, fontWeight: FontWeight.w600);
  static const caption = TextStyle(color: CcColors.inkMuted, fontSize: 12, height: 1.4);
  static const micro = TextStyle(
      color: CcColors.inkMuted, fontSize: 11, height: 1.3, fontWeight: FontWeight.w600);

  /// Above a section's title: what kind of thing follows.
  static const eyebrow = TextStyle(
      color: CcColors.inkMuted, fontSize: 10.5, height: 1.2, fontWeight: FontWeight.w800,
      letterSpacing: 1.4);

  static const button = TextStyle(fontSize: 14, height: 1.2, fontWeight: FontWeight.w700,
      letterSpacing: 0.1);
  static const price = TextStyle(
      color: CcColors.price, fontSize: 15, fontWeight: FontWeight.w800, fontFeatures: _tabular);

  /// For a number inside running text.
  static TextStyle figures(TextStyle base) => base.copyWith(fontFeatures: _tabular);
}

/// Spacing: a 4-point scale.
abstract final class CcSpace {
  static const x1 = 4.0;
  static const x2 = 8.0;
  static const x3 = 12.0;
  static const x4 = 16.0;
  static const x5 = 20.0;
  static const x6 = 24.0;
  static const x8 = 32.0;

  /// The page's side margin.
  static const gutter = 16.0;

  /// Between two sections of a destination.
  static const section = 26.0;

  /// Inside a panel.
  static const panel = EdgeInsets.all(16);

  /// Smallest touch target for anything tappable (Material asks 48).
  static const touch = 48.0;
}

abstract final class CcRadius {
  static const sm = 10.0;
  static const md = 14.0;
  static const lg = 20.0;
  static const xl = 26.0;
  static const pill = 999.0;
}

abstract final class CcShadows {
  /// A panel sitting a little above the canvas.
  static const panel = [
    BoxShadow(color: Color(0x66000000), blurRadius: 24, spreadRadius: -10, offset: Offset(0, 12)),
  ];

  /// A coloured light around the panel that leads a screen: the store
  /// card's two lights, violet all round and a second colour falling below.
  static List<BoxShadow> glow(Color color, {Color? below, double strength = 1}) => [
        BoxShadow(color: color.withOpacity(0.14 * strength), blurRadius: 22),
        BoxShadow(
            color: (below ?? color).withOpacity(0.10 * strength), blurRadius: 30,
            offset: const Offset(0, 10)),
      ];

  /// Under a gradient button (GradientButton's).
  static List<BoxShadow> button(Color color, {double strength = 1}) => [
        BoxShadow(
            color: color.withOpacity(0.35 * strength), blurRadius: 16, offset: const Offset(0, 6)),
      ];

  /// Under the selected tab or segment (the dashboard's tab switcher).
  static final selected = <BoxShadow>[
    BoxShadow(color: BrokaColors.neonBlue.withOpacity(0.25), blurRadius: 10),
  ];
}

abstract final class CcGradients {
  /// BROKA's own: primary buttons, the selected tab, Zeno. Left to right,
  /// as GradientButton and the dashboard's tabs run it.
  static const brand = LinearGradient(
      colors: [BrokaColors.neonPurple, BrokaColors.neonBlue],
      begin: Alignment.centerLeft, end: Alignment.centerRight);

  /// Text that carries BROKA's identity: a title, the store's name on its
  /// banner (the Seller Dashboard's store card writes it in these).
  static const titleInk = [Color(0xFFFFFFFF), Color(0xFFE2D4FF), Color(0xFF9ED8FF)];

  /// The light washing down from the top of the screen, as it does on the
  /// Seller Dashboard.
  static final wash = RadialGradient(
    center: Alignment.topCenter,
    radius: 1.2,
    colors: [BrokaColors.neonPurple.withOpacity(0.13), Colors.transparent],
    stops: const [0.0, 0.55],
  );

  /// A panel's edge: violet where the light catches its top corner, the
  /// app's border along the sides, a little blue at the far corner.
  static LinearGradient edge(Color light, {double strength = 1}) => LinearGradient(
        colors: [
          light.withOpacity(0.55 * strength),
          BrokaColors.border,
          BrokaColors.border,
          BrokaColors.neonBlue.withOpacity(0.28 * strength),
        ],
        stops: const [0.0, 0.32, 0.72, 1.0],
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
      );

  /// Zeno's: brand into cyan, as the splash logo runs.
  static const zeno = LinearGradient(
      colors: BrokaColors.brandGradient, begin: Alignment.topLeft, end: Alignment.bottomRight);

  static const panel = LinearGradient(
      colors: [CcColors.panelTop, CcColors.panelBottom],
      begin: Alignment.topLeft, end: Alignment.bottomRight);

  /// A panel lit by [color] from its top-left corner.
  static LinearGradient tinted(Color color, {double strength = 1}) => LinearGradient(
        colors: [
          Color.alphaBlend(color.withOpacity(0.16 * strength), CcColors.panelTop),
          CcColors.panelTop,
          CcColors.panelBottom,
        ],
        stops: const [0.0, 0.45, 1.0],
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
      );
}

/// The icon for each idea, so "visitors" is the same picture on every
/// destination.
abstract final class CcIcons {
  static const overview = Icons.space_dashboard_outlined;
  static const overviewOn = Icons.space_dashboard_rounded;
  static const products = Icons.inventory_2_outlined;
  static const productsOn = Icons.inventory_2_rounded;
  static const marketing = Icons.campaign_outlined;
  static const marketingOn = Icons.campaign_rounded;
  static const orders = Icons.receipt_long_outlined;
  static const ordersOn = Icons.receipt_long_rounded;
  static const settings = Icons.tune_outlined;
  static const settingsOn = Icons.tune_rounded;

  static const visitors = Icons.people_alt_rounded;
  static const views = Icons.visibility_rounded;
  static const saves = Icons.bookmark_rounded;
  static const chats = Icons.forum_rounded;
  static const interested = Icons.handshake_rounded;
  static const shares = Icons.ios_share_rounded;
  static const live = Icons.sensors_rounded;
  static const rating = Icons.star_rounded;
  static const reply = Icons.bolt_rounded;
}

/// Whether ambient motion runs: a pulse, a count-up, a chart that draws
/// itself in. Off in widget tests (MyStoreScreen.animateBackground false),
/// where an animation that never ends makes pumpAndSettle time out, and
/// off under the OS reduce-motion setting. One-shot transitions that
/// confirm something the user did (a tab sliding, a sheet opening) are not
/// ambient and follow BrokaMotion alone.
class CcMotionScope extends InheritedWidget {
  const CcMotionScope({super.key, required this.ambient, required super.child});

  final bool ambient;

  static bool ambientOf(BuildContext context) {
    if (BrokaMotion.reduced(context)) return false;
    return context.dependOnInheritedWidgetOfExactType<CcMotionScope>()?.ambient ?? true;
  }

  @override
  bool updateShouldNotify(CcMotionScope oldWidget) => oldWidget.ambient != ambient;
}
