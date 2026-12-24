// The bar at the top of a store's pages in the app - the same on the shop
// and on Store details, as the web store header (StoreHeader.tsx) is:
// back, the store's name and tick with "Store on BROKA" under it, and the
// actions the page needs. Messaging and the cart are on the dock below.
import 'package:flutter/material.dart';

import '../../../../main.dart' show BrokaColors;
import '../../domain/models/store.dart';

const _accent = Color(0xFFB69CFF);

class StoreTopBar extends StatelessWidget {
  const StoreTopBar({
    super.key,
    required this.store,
    required this.onShare,
    this.onDetails,
    this.onFollow,
    this.following = false,
    this.followBusy = false,
    this.followerCount = 0,
    this.isOwner = false,
    this.showFollow = false,
  });

  final Store store;
  final VoidCallback onShare;

  /// The info button: opens Store details from the shop, and scrolls back
  /// to the top when this already is Store details. Null hides it.
  final VoidCallback? onDetails;
  final VoidCallback? onFollow;
  final bool following;
  final bool followBusy;
  final int followerCount;
  final bool isOwner;

  /// The Follow button belongs to the shop; the web About page has no
  /// Follow in its header.
  final bool showFollow;

  @override
  Widget build(BuildContext context) {
    final verified = store.owner?.verified ?? false;
    // The buyer's actions with the store; the owner gets Manage instead,
    // and a paused store offers nothing until it is back.
    final buyerActions = showFollow && !isOwner && store.isActive && onFollow != null;
    final followers = followerCount > 0
        ? ' · $followerCount follower${followerCount == 1 ? '' : 's'}'
        : '';
    // 40 wide, not 48: three actions plus the back arrow must leave room
    // for the store's name on a 360dp phone.
    final compact = IconButton.styleFrom(
      minimumSize: const Size(40, 48),
      padding: EdgeInsets.zero,
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
    );
    return SliverAppBar(
      pinned: true,
      // Opaque: the page scrolls up under it.
      backgroundColor: BrokaColors.bg,
      surfaceTintColor: Colors.transparent,
      iconTheme: const IconThemeData(color: BrokaColors.textHigh),
      titleSpacing: 12,
      title: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(children: [
            Flexible(
              child: Text(store.name,
                  key: const Key('store-hero-name'),
                  maxLines: 1, overflow: TextOverflow.ellipsis,
                  style: const TextStyle(color: BrokaColors.textHigh, fontSize: 18,
                      fontWeight: FontWeight.w800, height: 1.15)),
            ),
            if (verified) ...[
              const SizedBox(width: 5),
              const Icon(Icons.verified_rounded, color: BrokaColors.success, size: 16),
            ],
          ]),
          const Text('Store on BROKA',
              maxLines: 1, overflow: TextOverflow.ellipsis,
              style: TextStyle(color: BrokaColors.textMid, fontSize: 10.5,
                  fontWeight: FontWeight.w600, letterSpacing: 0.3, height: 1.25)),
        ],
      ),
      actions: [
        if (buyerActions)
          Semantics(
            button: true,
            label: following ? 'Following' : 'Follow',
            child: IconButton(
              key: const Key('store-follow-button'),
              tooltip: (following ? 'Following' : 'Follow') + followers,
              style: compact,
              icon: followBusy
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(
                          strokeWidth: 2, color: BrokaColors.textHigh),
                    )
                  : Icon(following ? Icons.check_rounded : Icons.person_add_outlined),
              onPressed: onFollow,
            ),
          ),
        if (onDetails != null)
          IconButton(
            key: const Key('store-details-button'),
            tooltip: 'More about this store',
            style: compact,
            icon: const Icon(Icons.info_outline_rounded),
            onPressed: onDetails,
          ),
        IconButton(
          tooltip: 'Share store',
          style: compact,
          icon: const Icon(Icons.ios_share_rounded),
          onPressed: onShare,
        ),
        if (isOwner)
          TextButton(
            onPressed: () => Navigator.of(context).pushNamed('/store-manage'),
            child: const Text('Manage', style: TextStyle(color: _accent,
                fontWeight: FontWeight.w700)),
          ),
        const SizedBox(width: 4),
      ],
    );
  }
}
