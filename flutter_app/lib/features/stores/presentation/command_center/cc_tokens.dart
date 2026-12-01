// BROKA — the store command centre's design tokens.
//
// My Store's five destinations (Overview, Products, Marketing, Orders,
// Settings) used to style themselves: each file had its own `_card`, its
// own section label and its own idea of a chip, so a panel on Products and
// a panel on Orders were cousins rather than the same panel. These are the
// only values the redesigned screens use. "Cc" is the command centre, the
// way main.dart's `Dm` widgets are its "Dark Matter" ones.
//
// Built on BrokaColors - the brand stays BROKA's - with three additions the
// old screens lacked:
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

  /// A panel: glass over the constellation, opaque enough (95%) that the
  /// moving stars never run behind words someone has to read.
  static const panelTop = Color(0xF2121D39);
  static const panelBottom = Color(0xF20A1226);

  /// A tile inside a panel (a KPI, an action) and an inset well (a field).
  static const raised = Color(0xB3182648);
  static const sunken = Color(0xCC070C1A);

  /// The chrome: the command bar and the navigation bar.
  static const chrome = Color(0xF5060A15);

  static const hairline = Color(0x17FFFFFF);
  static const hairlineStrong = Color(0x29FFFFFF);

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
        CcTone.info => CcColors.cyan,
        CcTone.success => CcColors.success,
        CcTone.warning => CcColors.warning,
        CcTone.danger => CcColors.danger,
      };

  /// Text in this tone, readable on a panel.
  Color get ink => switch (this) {
        CcTone.neutral => CcColors.inkSoft,
        CcTone.brand => CcColors.violetInk,
        CcTone.info => CcColors.cyan,
        CcTone.success => CcColors.successInk,
        CcTone.warning => CcColors.warningInk,
        CcTone.danger => CcColors.dangerInk,
      };

  Color fill([double strength = 1]) => color.withOpacity(0.14 * strength);
  Color border([double strength = 1]) => color.withOpacity(0.42 * strength);
}

/// The type scale. Roboto on Android (the theme's Georgia is not on the
/// phone, so Flutter falls back to the system face); sizes are logical px.
abstract final class CcText {
  static const _tabular = [FontFeature.tabularFigures()];

  /// The hero figure of a panel.
  static const display = TextStyle(
      color: CcColors.ink, fontSize: 34, height: 1.0, fontWeight: FontWeight.w800,
      letterSpacing: -1.0, fontFeatures: _tabular);

  /// A KPI's value.
  static const metric = TextStyle(
      color: CcColors.ink, fontSize: 22, height: 1.05, fontWeight: FontWeight.w800,
      letterSpacing: -0.4, fontFeatures: _tabular);
  static const metricSmall = TextStyle(
      color: CcColors.ink, fontSize: 17, height: 1.1, fontWeight: FontWeight.w800,
      letterSpacing: -0.2, fontFeatures: _tabular);

  /// The store's name.
  static const headline = TextStyle(
      color: CcColors.ink, fontSize: 21, height: 1.15, fontWeight: FontWeight.w800,
      letterSpacing: -0.4);

  /// A panel's title.
  static const title = TextStyle(
      color: CcColors.ink, fontSize: 16, height: 1.25, fontWeight: FontWeight.w700,
      letterSpacing: -0.2);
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

  /// A coloured light under something that matters (a hero, a primary
  /// button, the selected tab).
  static List<BoxShadow> glow(Color color, {double strength = 1}) => [
        BoxShadow(
            color: color.withOpacity(0.26 * strength), blurRadius: 26, spreadRadius: -6,
            offset: const Offset(0, 8)),
      ];
}

abstract final class CcGradients {
  /// BROKA's own: primary buttons, the selected tab, Zeno.
  static const brand = LinearGradient(
      colors: [BrokaColors.neonPurple, BrokaColors.neonBlue],
      begin: Alignment.topLeft, end: Alignment.bottomRight);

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
