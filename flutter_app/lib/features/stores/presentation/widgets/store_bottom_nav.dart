// The store's floating navigation dock along the bottom of the shop - the
// app's copy of the web store's dock (web/src/components/StoreBottomNav.tsx,
// the Store menu on a phone). A rounded bar that floats over the catalogue,
// with the shop's sections in thumb reach:
//
//   Home      the store's front page: Store details (its photos, owner,
//             reviews, about and location)
//   Shop      the shop itself: scrolls back to the top of the catalogue
//   Messages  the buyer's conversation with this store: the store-general
//             direct chat (role buyer), keyed by the store itself
//   Cart      this store's cart, with how many items it holds
//
// Messages is absent for the store's own owner (they get Manage instead of
// a buyer's chat with themselves). Messages and Cart are absent when the
// store is paused: it sells nothing and answers no messages then.
//
// On the shop screen the parent hides the dock while the keyboard is up (the
// search box), so it never rides up over what the buyer is typing, as the
// web dock steps away too.
import 'package:flutter/material.dart';

import '../../../../main.dart' show BrokaColors;

/// The dock's tabs.
enum StoreDockTab { home, shop, messages, cart }

class StoreBottomNav extends StatelessWidget {
  const StoreBottomNav({
    super.key,
    required this.selected,
    required this.onHome,
    required this.onShop,
    this.onMessages,
    this.onCart,
    this.cartCount = 0,
  });

  /// The tab the buyer is on: the shop, on the shop screen.
  final StoreDockTab selected;
  final VoidCallback onHome;
  final VoidCallback onShop;

  /// Null hides the tab: the store's owner, or a paused store.
  final VoidCallback? onMessages;

  /// Null hides the tab: a paused store.
  final VoidCallback? onCart;

  /// How many items the store's cart holds, for the Cart tab's badge.
  final int cartCount;

  @override
  Widget build(BuildContext context) => SafeArea(
        top: false,
        minimum: const EdgeInsets.only(bottom: 10),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12),
          child: Container(
            key: const Key('store-dock'),
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 7),
            decoration: BoxDecoration(
              color: const Color(0xFF0B1022).withOpacity(0.97),
              borderRadius: BorderRadius.circular(26),
              border: Border.all(color: Colors.white.withOpacity(0.10)),
              boxShadow: [
                BoxShadow(
                    color: Colors.black.withOpacity(0.55),
                    blurRadius: 24,
                    offset: const Offset(0, 8)),
              ],
            ),
            child: Row(children: [
              _DockTabButton(
                tabKey: const Key('store-dock-home'),
                label: 'Home',
                icon: Icons.home_outlined,
                selectedIcon: Icons.home_rounded,
                selected: selected == StoreDockTab.home,
                onTap: onHome,
              ),
              _DockTabButton(
                tabKey: const Key('store-dock-shop'),
                label: 'Shop',
                icon: Icons.grid_view_outlined,
                selectedIcon: Icons.grid_view_rounded,
                selected: selected == StoreDockTab.shop,
                onTap: onShop,
              ),
              if (onMessages != null)
                _DockTabButton(
                  tabKey: const Key('store-dock-messages'),
                  label: 'Messages',
                  icon: Icons.chat_bubble_outline_rounded,
                  selectedIcon: Icons.chat_bubble_rounded,
                  selected: selected == StoreDockTab.messages,
                  onTap: onMessages!,
                ),
              if (onCart != null)
                _DockTabButton(
                  tabKey: const Key('store-dock-cart'),
                  label: 'Cart',
                  icon: Icons.shopping_cart_outlined,
                  selectedIcon: Icons.shopping_cart_rounded,
                  selected: selected == StoreDockTab.cart,
                  onTap: onCart!,
                  badgeCount: cartCount,
                ),
            ]),
          ),
        ),
      );
}

/// One tab of the dock: its picture in a pill that lights violet while it is
/// the current section, and its name under it. The Cart tab also carries the
/// cart's count.
class _DockTabButton extends StatelessWidget {
  const _DockTabButton({
    required this.tabKey,
    required this.label,
    required this.icon,
    required this.selectedIcon,
    required this.selected,
    required this.onTap,
    this.badgeCount = 0,
  });

  final Key tabKey;
  final String label;
  final IconData icon;
  final IconData selectedIcon;
  final bool selected;
  final VoidCallback onTap;
  final int badgeCount;

  @override
  Widget build(BuildContext context) {
    final tint = selected ? Colors.white : BrokaColors.textMid;
    final items = badgeCount > 0
        ? 'Cart, $badgeCount item${badgeCount == 1 ? '' : 's'}'
        : 'Cart';
    return Expanded(
      child: Semantics(
        button: true,
        selected: selected,
        label: label == 'Cart' ? items : label,
        excludeSemantics: true,
        child: GestureDetector(
          key: tabKey,
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 2),
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              AnimatedContainer(
                duration: const Duration(milliseconds: 180),
                width: 46,
                height: 32,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  gradient: selected
                      ? const LinearGradient(
                          begin: Alignment.topLeft,
                          end: Alignment.bottomRight,
                          colors: [Color(0xFF7A5CF0), Color(0xFF5480F2)],
                        )
                      : null,
                  borderRadius: BorderRadius.circular(14),
                  boxShadow: selected
                      ? [
                          BoxShadow(
                              color: const Color(0xFF7A5CF0).withOpacity(0.45),
                              blurRadius: 12),
                        ]
                      : null,
                ),
                child: Stack(clipBehavior: Clip.none, children: [
                  Icon(selected ? selectedIcon : icon, size: 21, color: tint),
                  if (badgeCount > 0)
                    Positioned(
                      right: -9,
                      top: -6,
                      child: Container(
                        constraints: const BoxConstraints(minWidth: 16),
                        height: 16,
                        padding: const EdgeInsets.symmetric(horizontal: 4),
                        alignment: Alignment.center,
                        decoration: BoxDecoration(
                          color: BrokaColors.gold,
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(
                              color: const Color(0xFF0B1022), width: 1.5),
                        ),
                        child: Text(badgeCount > 99 ? '99+' : '$badgeCount',
                            key: const Key('store-dock-cart-count'),
                            maxLines: 1,
                            textScaler: TextScaler.noScaling,
                            style: const TextStyle(
                                color: Colors.white,
                                fontSize: 9.5,
                                fontWeight: FontWeight.w800,
                                height: 1.0)),
                      ),
                    ),
                ]),
              ),
              const SizedBox(height: 3),
              Text(label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                      fontSize: 10.5,
                      height: 1.1,
                      color: tint,
                      fontWeight:
                          selected ? FontWeight.w700 : FontWeight.w500)),
            ]),
          ),
        ),
      ),
    );
  }
}
