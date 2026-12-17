// BROKA — Marketing Studio, built around Zeno.
//
// The Studio is one conversation. Zeno is the seller's marketing partner: it
// reads this store's live products and the campaigns BROKA counted on the
// server, and answers in ordinary language. The seller types a question, gets
// an answer with real product facts, and can ask a follow-up ("make it
// shorter") without repeating the product.
//
//   _ZenoHeader / _StudioToolsRow   who is talking, and the three tools
//   _ZenoConversation               the transcript, composer and retry
//   _CampaignsScreen                saved campaigns and a new one
//   _CreativeStudioTab              poster, caption, video script
//   _AdsGuidanceTab                 the Meta Ads checklist
//   CampaignBuilderScreen           what to promote, then generate
//   CampaignDetailScreen            previews, edits, tracked links, counts
//
// The tools are pushed on top of the conversation, never swapped into it, so
// coming back keeps every turn and the seller's place in the thread.
//
// Boundaries the screens keep, because the backend does:
//   * Product facts and prices come from the server's copy of the seller's
//     listings; the app only names product ids.
//   * Nothing is posted or scheduled. A TikTok script is shown as a script.
//   * No screen shows reach, impressions, ad spend, sales or revenue: BROKA
//     does not measure them, and the counts shown are the events the server
//     actually recorded.
//   * Generating replaces this campaign's creatives. Editing a caption edits
//     the campaign, never the seller's listing.
//   * This conversation lives on this screen only. There is no saved
//     transcript, and the welcome says so rather than implying one.
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../../core/utils/result.dart';
import '../../../main.dart' show BrokaColors, ZoneGlowText;
import '../../../widgets/broka_image.dart';
import '../../../widgets/constellation_background.dart';
import '../../../theme/motion.dart';
import '../../../widgets/zeno_avatar.dart';
import '../data/creative_share.dart';
import '../data/repositories/stores_repository.dart';
import '../domain/models/marketing_sidekick.dart';
import '../domain/models/store.dart';
import '../domain/models/store_campaign.dart';
import '../domain/models/store_product.dart';
import 'command_center/command_center.dart';
import 'store_zeno.dart';

part 'marketing_studio_components.dart';
part 'marketing_zeno_welcome.dart';
part 'marketing_zeno_conversation.dart';
part 'marketing_zeno_message.dart';
part 'marketing_zeno_tools.dart';
part 'marketing_campaigns_screen.dart';
part 'marketing_creative_section.dart';
part 'marketing_ads_section.dart';
part 'marketing_platform_guide_sheet.dart';
part 'marketing_video_script_sheet.dart';
part 'marketing_campaign_builder.dart';
part 'marketing_campaign_detail.dart';

class MarketingStudioTab extends StatefulWidget {
  const MarketingStudioTab(
      {super.key, required this.store, required this.repo, this.pendingQuestion});
  final Store store;
  final StoresRepository repo;

  /// A question asked of Zeno from another part of My Store ("Which of my
  /// products should I promote first?"). The Studio asks it as soon as it
  /// is open, as if the seller had typed it, and clears it.
  final ValueNotifier<String?>? pendingQuestion;

  @override
  State<MarketingStudioTab> createState() => _MarketingStudioTabState();
}

class _MarketingStudioTabState extends State<MarketingStudioTab> {
  /// A new key rebuilds the conversation with a clean transcript. It is the
  /// "new conversation" action, not a saved-history feature: leaving the
  /// Studio ends the thread, and nothing pretends otherwise.
  GlobalKey<_ZenoConversationState> _conversation = GlobalKey();

  void _newConversation() => setState(() => _conversation = GlobalKey());

  @override
  void initState() {
    super.initState();
    widget.pendingQuestion?.addListener(_askPending);
    // After the first frame: the conversation has to exist to be asked.
    WidgetsBinding.instance.addPostFrameCallback((_) => _askPending());
  }

  @override
  void didUpdateWidget(MarketingStudioTab old) {
    super.didUpdateWidget(old);
    if (old.pendingQuestion != widget.pendingQuestion) {
      old.pendingQuestion?.removeListener(_askPending);
      widget.pendingQuestion?.addListener(_askPending);
    }
  }

  @override
  void dispose() {
    widget.pendingQuestion?.removeListener(_askPending);
    super.dispose();
  }

  void _askPending() {
    final pending = widget.pendingQuestion;
    final question = pending?.value;
    final conversation = _conversation.currentState;
    if (!mounted || question == null || conversation == null) return;
    pending!.value = null;
    conversation._send(question);
  }

  void _openCreative([SidekickAction? action]) {
    _push(_StudioToolScreen(
      title: 'Creative Studio',
      subtitle: 'Make the post, then share it yourself',
      child: _CreativeStudioTab(
        store: widget.store,
        repo: widget.repo,
        initialProductId: action?.productId,
        initialPlatform: action?.platform,
        initialObjective: action?.objective,
        initialFormat: action?.creativeFormat,
      ),
    ));
  }

  void _openAds([SidekickAction? action]) {
    _push(_StudioToolScreen(
      title: 'Meta Ads',
      subtitle: 'A plan you finish in Ads Manager',
      child: _AdsGuidanceTab(
        store: widget.store,
        repo: widget.repo,
        initialProductId: action?.productId,
      ),
    ));
  }

  void _openCampaigns() {
    _push(_CampaignsScreen(store: widget.store, repo: widget.repo));
  }

  void _push(Widget screen) {
    Navigator.of(context).push(MaterialPageRoute(builder: (_) => screen));
  }

  /// A button Zeno offered, or one inside a tool. Each one only opens a real
  /// screen with the same context already chosen - nothing is created until
  /// the seller acts there.
  Future<void> _handleAction(SidekickAction action, BuildContext host) async {
    switch (action.type) {
      case 'creative_studio':
        _openCreative(action);
      case 'meta_ads':
        _openAds(action);
      case 'platform_guide':
        if (action.platform != null) {
          await showPlatformGuideSheet(
            host,
            repo: widget.repo,
            storeId: widget.store.id,
            platform: action.platform!,
            onAction: (next) => _handleAction(next, host),
          );
        }
      case 'video_script':
        await showVideoScriptSheet(
          host,
          repo: widget.repo,
          storeId: widget.store.id,
          initialPlatform: action.platform,
          initialProductId: action.productId,
        );
      default:
        break;
    }
  }

  /// A campaign planned from the Studio's channel picker: the builder,
  /// with the platforms already chosen. Nothing is created until the
  /// seller generates or saves it there.
  Future<void> _planCampaign(Set<CampaignPlatform> platforms) async {
    await Navigator.of(context).push(MaterialPageRoute(
        builder: (_) => CampaignBuilderScreen(
            store: widget.store, repo: widget.repo, initialPlatforms: platforms)));
  }

  /// What Zeno offers from My Store's bar while the Studio is in front:
  /// the Studio's own first questions, asked here as if typed, and its
  /// tools.
  StoreZenoBrief get _brief => StoreZenoBrief(
        destination: StoreDestination.marketing,
        headline: 'Ask me how to sell more at ${widget.store.name}. I answer from your live '
            "products and the campaigns BROKA counted.",
        asks: [
          for (final (i, q) in _ZenoWelcome.starters.indexed)
            StoreZenoAsk(
              id: 'starter-$i',
              label: q.text,
              icon: q.icon,
              onTap: () => _conversation.currentState?._send(q.text),
            ),
          StoreZenoAsk(
            id: 'campaigns',
            label: 'Open my campaigns',
            icon: Icons.collections_bookmark_outlined,
            onTap: _openCampaigns,
          ),
        ],
      );

  @override
  Widget build(BuildContext context) {
    return StoreZenoPublisher(
      brief: _brief,
      child: Column(
        key: const Key('marketing-studio'),
        children: [
          _ZenoHeader(store: widget.store, onNewConversation: _newConversation),
          _StudioToolsRow(
            onCreative: () => _openCreative(),
            onCampaigns: _openCampaigns,
            onAds: () => _openAds(),
          ),
          Expanded(
            child: _ZenoConversation(
              key: _conversation,
              store: widget.store,
              repo: widget.repo,
              onAction: (action) => _handleAction(action, context),
              onPlan: _planCampaign,
            ),
          ),
        ],
      ),
    );
  }
}

/// Who is talking: Zeno, for this store - the Studio's one line of
/// identity, and the way to start the thread again.
class _ZenoHeader extends StatelessWidget {
  const _ZenoHeader({required this.store, required this.onNewConversation});
  final Store store;
  final VoidCallback onNewConversation;

  @override
  Widget build(BuildContext context) {
    final products = store.listingCount;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 8, 8),
      child: Row(
        children: [
          const _ZenoMark(size: 42),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('MARKETING STUDIO', style: CcText.eyebrow),
                const SizedBox(height: 3),
                Text(
                  'Zeno · $products live product${products == 1 ? '' : 's'}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: CcText.titleSmall,
                ),
              ],
            ),
          ),
          IconButton(
            key: const Key('zeno-new-chat'),
            tooltip: 'New conversation',
            onPressed: onNewConversation,
            icon: const Icon(Icons.add_comment_outlined,
                size: 21, color: CcColors.inkSoft),
          ),
        ],
      ),
    );
  }
}
