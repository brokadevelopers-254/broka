// BROKA — the store command centre's chrome: the bar across the top and
// the navigation along the bottom.
//
// The five destinations used to be pills in a collapsing header, 12px at
// five across on a narrow phone and out of the thumb's reach. They are a
// bottom navigation bar now: icons with their words, the selected one lit
// in BROKA's gradient, and a count where something waits on the owner.
// It follows the TabController's animation, so the light slides as a
// destination changes.
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../../theme/motion.dart';
import 'cc_tokens.dart';

class CcNavDestination {
  const CcNavDestination({
    required this.label,
    required this.icon,
    required this.selectedIcon,
    this.badge = 0,
    this.badgeTone = CcTone.warning,
    this.badgeMeaning,
  });

  final String label;
  final IconData icon;
  final IconData selectedIcon;

  /// Things waiting on the owner here; 0 shows nothing.
  final int badge;
  final CcTone badgeTone;

  /// What the count means, for a screen reader: "need your answer".
  final String? badgeMeaning;
}

class CcNavBar extends StatelessWidget {
  const CcNavBar({
    super.key,
    required this.controller,
    required this.destinations,
    this.itemKey,
  });

  final TabController controller;
  final List<CcNavDestination> destinations;

  /// The key for the item at an index (tests and Zeno find them by it).
  final Key Function(int index)? itemKey;

  static const height = 64.0;

  @override
  Widget build(BuildContext context) {
    final animation = controller.animation!;
    final bottom = MediaQuery.paddingOf(context).bottom;
    return Container(
      decoration: const BoxDecoration(
        color: CcColors.chrome,
        border: Border(top: BorderSide(color: CcColors.hairline)),
        boxShadow: [BoxShadow(color: Color(0xAA000000), blurRadius: 20, offset: Offset(0, -6))],
      ),
      padding: EdgeInsets.only(bottom: bottom),
      child: SizedBox(
        height: height,
        // The labels grow with the phone's text size up to 1.3x; past that
        // five of them no longer fit under their icons. The icons and the
        // spoken labels carry the rest.
        child: MediaQuery.withClampedTextScaling(
          maxScaleFactor: 1.3,
          child: LayoutBuilder(builder: (context, box) {
          final w = box.maxWidth / destinations.length;
          // Labels shrink before they wrap or clip: five across a 320dp
          // phone leaves 64dp each, and "Marketing" must stay whole.
          final fontSize = w < 70 ? 10.5 : 11.5;
          return AnimatedBuilder(
            animation: animation,
            builder: (context, _) {
              final position = animation.value;
              return Stack(children: [
                // The light behind the selected icon, sliding with the tab.
                Positioned(
                  left: position * w + (w - 52) / 2,
                  top: 7,
                  width: 52,
                  height: 30,
                  child: IgnorePointer(
                    child: Container(
                      decoration: BoxDecoration(
                        gradient: LinearGradient(colors: [
                          CcColors.violet.withOpacity(0.55),
                          CcColors.blue.withOpacity(0.45),
                        ]),
                        borderRadius: BorderRadius.circular(CcRadius.pill),
                        boxShadow: CcShadows.glow(CcColors.violet, strength: 0.9),
                      ),
                    ),
                  ),
                ),
                Row(children: [
                  for (var i = 0; i < destinations.length; i++)
                    Expanded(
                      child: _NavItem(
                        key: itemKey?.call(i),
                        destination: destinations[i],
                        // How selected this item is, 0..1, as the tab moves.
                        selectedness: (1 - (position - i).abs()).clamp(0.0, 1.0),
                        selected: controller.index == i,
                        fontSize: fontSize,
                        onTap: () {
                          if (controller.index == i) return;
                          HapticFeedback.selectionClick();
                          controller.animateTo(i,
                              duration: BrokaMotion.reduced(context) ? Duration.zero : kTabScrollDuration);
                        },
                      ),
                    ),
                ]),
              ]);
            },
          );
        }),
        ),
      ),
    );
  }
}

class _NavItem extends StatelessWidget {
  const _NavItem({
    super.key,
    required this.destination,
    required this.selectedness,
    required this.selected,
    required this.fontSize,
    required this.onTap,
  });

  final CcNavDestination destination;
  final double selectedness;
  final bool selected;
  final double fontSize;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final d = destination;
    final on = selectedness > 0.5;
    final color = Color.lerp(CcColors.inkMuted, Colors.white, selectedness)!;
    final badge = d.badge;
    return Semantics(
      button: true,
      selected: selected,
      hint: badge > 0 ? '$badge ${d.badgeMeaning ?? 'waiting'}' : null,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
          SizedBox(
            height: 30,
            width: 52,
            child: Stack(clipBehavior: Clip.none, alignment: Alignment.center, children: [
              Icon(on ? d.selectedIcon : d.icon, size: 22, color: color),
              if (badge > 0)
                Positioned(
                  right: 6,
                  top: 0,
                  child: ExcludeSemantics(
                    child: Container(
                      constraints: const BoxConstraints(minWidth: 17),
                      height: 17,
                      padding: const EdgeInsets.symmetric(horizontal: 4),
                      alignment: Alignment.center,
                      decoration: BoxDecoration(
                        color: d.badgeTone.color,
                        borderRadius: BorderRadius.circular(9),
                        border: Border.all(color: CcColors.chrome, width: 1.6),
                      ),
                      child: Text(badge > 99 ? '99+' : '$badge',
                          style: const TextStyle(
                              color: Colors.black, fontSize: 10, fontWeight: FontWeight.w900, height: 1.1)),
                    ),
                  ),
                ),
            ]),
          ),
          const SizedBox(height: 4),
          Text(d.label,
              maxLines: 1,
              overflow: TextOverflow.fade,
              softWrap: false,
              style: TextStyle(
                color: on ? CcColors.ink : CcColors.inkMuted,
                fontSize: fontSize,
                fontWeight: on ? FontWeight.w800 : FontWeight.w600,
                letterSpacing: 0.1,
              )),
        ]),
      ),
    );
  }
}

/// The bar across the top: back, whose store this is, and the few things
/// reachable from every destination.
class CcCommandBar extends StatelessWidget {
  const CcCommandBar({
    super.key,
    required this.title,
    this.subtitle,
    this.leading,
    this.avatar,
    this.actions = const [],
  });

  final Widget title;
  final Widget? subtitle;
  final Widget? leading;
  final Widget? avatar;
  final List<Widget> actions;

  static const height = 60.0;

  @override
  Widget build(BuildContext context) {
    final top = MediaQuery.paddingOf(context).top;
    return Container(
      padding: EdgeInsets.only(top: top),
      decoration: const BoxDecoration(
        color: CcColors.chrome,
        border: Border(bottom: BorderSide(color: CcColors.hairline)),
      ),
      // At least [height]; taller when large text needs it, rather than
      // clipping the title. The title and its line stay one line each.
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: height),
        child: Row(children: [
          if (leading != null) leading! else const SizedBox(width: 12),
          if (avatar != null) ...[avatar!, const SizedBox(width: 10)],
          Expanded(
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: DefaultTextStyle.merge(
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                softWrap: false,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [title, if (subtitle != null) ...[const SizedBox(height: 1), subtitle!]],
                ),
              ),
            ),
          ),
          ...actions,
          const SizedBox(width: 4),
        ]),
      ),
    );
  }
}
