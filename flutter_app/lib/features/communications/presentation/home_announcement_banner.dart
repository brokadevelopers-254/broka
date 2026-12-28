// Unread announcements on Home.
//
// The announcements centre only helps someone who opens it. An admin
// notice - an app update, a maintenance window - sits at the top of Home
// while it is unread, like the other in-app notices, and disappears once
// it has been opened (opening the detail is the read). The newest unread
// announcement is shown; any others are counted with a way into the
// announcements centre. Renders nothing for a guest, an empty feed, or
// when no AnnouncementsState is provided (e.g. a screen test).
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../../main.dart' show BrokaColors;
import '../domain/models/announcement.dart';
import 'announcement_presentation.dart';
import 'announcements_state.dart';

class HomeAnnouncementBanner extends StatelessWidget {
  const HomeAnnouncementBanner({super.key});

  static const Key bannerKey = Key('home-announcement-banner');

  /// Unread, unexpired announcements, newest published first. The id breaks
  /// ties so the order never depends on the feed's own ordering.
  static List<Announcement> unread(AnnouncementsState state) {
    final items =
        state.items.where((a) => !a.isRead && !a.isExpired).toList();
    items.sort((a, b) {
      final at = a.publishedAt;
      final bt = b.publishedAt;
      if (at != null && bt != null) {
        final byTime = bt.compareTo(at);
        if (byTime != 0) return byTime;
      } else if (at != null) {
        return -1;
      } else if (bt != null) {
        return 1;
      }
      return b.id.compareTo(a.id);
    });
    return items;
  }

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AnnouncementsState?>();
    if (state == null) return const SizedBox.shrink();
    final unread = HomeAnnouncementBanner.unread(state);
    if (unread.isEmpty) return const SizedBox.shrink();
    final a = unread.first;
    final accent = AnnouncementPresentation.severityColor(a.severity);
    final typeLabel = AnnouncementPresentation.typeLabel(a.type);
    final isUpdate = a.type == AnnouncementType.productUpdate;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Semantics(
            button: true,
            label: 'Announcement: ${a.title}. $typeLabel. '
                '${isUpdate ? 'Tap to view the update.' : 'Tap to read.'}',
            excludeSemantics: true,
            child: GestureDetector(
              key: bannerKey,
              onTap: () => Navigator.of(context).pushNamed(
                '/announcement-detail',
                arguments: {'id': a.id},
              ),
              behavior: HitTestBehavior.opaque,
              child: Container(
                padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
                decoration: BoxDecoration(
                  color: BrokaColors.bgCard.withOpacity(0.97),
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(
                    color: BrokaColors.gold.withOpacity(0.55),
                    width: 1.2,
                  ),
                ),
                child:
                    Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  AnnouncementTypeBadge(announcement: a, size: 38),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Wrap(
                          spacing: 6,
                          runSpacing: 6,
                          children: [
                            AnnouncementPill(
                              label: typeLabel,
                              color: BrokaColors.neonBlue,
                              icon: AnnouncementPresentation.typeIcon(a.type),
                            ),
                            const AnnouncementPill(
                              label: 'New',
                              color: BrokaColors.gold,
                              icon: Icons.fiber_new_outlined,
                            ),
                          ],
                        ),
                        const SizedBox(height: 8),
                        Text(
                          a.title,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: BrokaColors.textHigh,
                            fontSize: 14.5,
                            fontWeight: FontWeight.w800,
                            height: 1.3,
                          ),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          a.body,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: BrokaColors.textMid,
                            fontSize: 12.5,
                            height: 1.4,
                          ),
                        ),
                        const SizedBox(height: 10),
                        Row(children: [
                          Text(
                            isUpdate ? 'View update' : 'Read announcement',
                            style: TextStyle(
                              color: accent,
                              fontSize: 12.5,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                          const SizedBox(width: 4),
                          Icon(Icons.arrow_forward_rounded,
                              size: 15, color: accent),
                        ]),
                      ],
                    ),
                  ),
                ]),
              ),
            ),
          ),
          if (unread.length > 1)
            Align(
              alignment: Alignment.centerRight,
              child: TextButton(
                key: const Key('home-announcement-view-all'),
                onPressed: () => Navigator.of(context).pushNamed('/announcements'),
                style: TextButton.styleFrom(
                  foregroundColor: BrokaColors.textMid,
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                  minimumSize: const Size(0, 32),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                child: Text(
                  'View all (${unread.length})',
                  style: const TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}
