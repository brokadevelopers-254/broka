// Zeno inside My Store.
//
// Over every other screen Zeno is an orb at the edge (zeno_launcher.dart).
// On the store dashboard that orb floated over the product rows' Pay
// buttons and the navigation, and it knew nothing about the store. Here
// Zeno is part of the dashboard instead:
//
//   * a button in the command bar, on every destination, with a light on
//     it when the destination in front has something that needs the owner;
//   * a brief at the top of a destination - one sentence and the way in;
//   * a panel (showStoreZenoPanel) that rises from the bottom with what
//     stands out on THIS destination, each with the action that deals with
//     it, and the ways to ask Zeno something: talk (the voice session that
//     follows the user from screen to screen), type (the Zeno tab), or ask
//     the Marketing Studio, which knows the store's products.
//
// Nothing here is a new AI feature. Each destination builds its brief from
// what it already loaded - the server's own advice cards (rules over
// measured deltas, stores/insights.py), counts, order deadlines, the setup
// checklist - and every action opens a screen or a tool the app already
// has. A brief that has nothing to go on says so instead of filling space.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import '../../../theme/motion.dart';
import '../../../widgets/zeno_avatar.dart';
import '../../zeno_assistant/zeno_session.dart';
import 'command_center/command_center.dart';

/// My Store's destinations, in the order the navigation shows them.
enum StoreDestination {
  overview('Overview'),
  products('Products'),
  marketing('Marketing'),
  orders('Orders'),
  settings('Settings');

  const StoreDestination(this.label);
  final String label;
}

/// One thing Zeno has to say about the destination in front.
class StoreZenoNote {
  const StoreZenoNote({
    required this.title,
    this.detail,
    this.tone = CcTone.info,
    this.icon = Icons.auto_awesome_rounded,
    this.actionLabel,
    this.onAction,
    this.id,
  });

  final String title;
  final String? detail;
  final CcTone tone;
  final IconData icon;
  final String? actionLabel;

  /// Opens what deals with it. The panel closes first.
  final VoidCallback? onAction;

  /// Stable, for tests: the advice code, "hidden-products"...
  final String? id;

  bool get needsOwner => tone == CcTone.warning || tone == CcTone.danger;
}

/// A question worth asking Zeno here, and where it is asked.
class StoreZenoAsk {
  const StoreZenoAsk({required this.label, required this.onTap, this.icon = Icons.north_east_rounded, this.id});
  final String label;
  final IconData icon;
  final VoidCallback onTap;
  final String? id;
}

/// What Zeno knows about one destination.
class StoreZenoBrief {
  const StoreZenoBrief({
    required this.destination,
    this.headline,
    this.notes = const [],
    this.asks = const [],
    this.unavailable,
  });

  final StoreDestination destination;

  /// One sentence: where things stand here.
  final String? headline;
  final List<StoreZenoNote> notes;
  final List<StoreZenoAsk> asks;

  /// Why there is nothing to read yet ("I can't see your numbers right now").
  final String? unavailable;

  int get needsOwner => notes.where((n) => n.needsOwner).length;
}

/// Every destination publishes its brief here; the bar's button and the
/// panel read the one in front.
class StoreZenoHub extends ChangeNotifier {
  final Map<StoreDestination, StoreZenoBrief> _briefs = {};
  bool _disposed = false;

  StoreZenoBrief? briefFor(StoreDestination d) => _briefs[d];

  void publish(StoreZenoBrief brief) {
    _briefs[brief.destination] = brief;
    // Told after the frame: a destination publishes while it builds.
    SchedulerBinding.instance.addPostFrameCallback((_) {
      if (!_disposed) notifyListeners();
    });
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}

class StoreZenoScope extends InheritedNotifier<StoreZenoHub> {
  const StoreZenoScope({super.key, required StoreZenoHub hub, required super.child}) : super(notifier: hub);

  static StoreZenoHub? of(BuildContext context) =>
      context.getInheritedWidgetOfExactType<StoreZenoScope>()?.notifier;
}

/// Put around a destination's content: hands [brief] to the hub whenever
/// it changes, without making the destination rebuild for it.
class StoreZenoPublisher extends StatefulWidget {
  const StoreZenoPublisher({super.key, required this.brief, required this.child});
  final StoreZenoBrief brief;
  final Widget child;

  @override
  State<StoreZenoPublisher> createState() => _StoreZenoPublisherState();
}

class _StoreZenoPublisherState extends State<StoreZenoPublisher> {
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    StoreZenoScope.of(context)?.publish(widget.brief);
  }

  @override
  void didUpdateWidget(StoreZenoPublisher old) {
    super.didUpdateWidget(old);
    StoreZenoScope.of(context)?.publish(widget.brief);
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

// ── The button in the command bar ───────────────────────────────────────────

class StoreZenoButton extends StatelessWidget {
  const StoreZenoButton({super.key, required this.destination, required this.onOpen, this.changes});

  /// The destination in front.
  final StoreDestination Function() destination;
  final VoidCallback onOpen;

  /// Fires when the destination in front changes (the TabController).
  final Listenable? changes;

  @override
  Widget build(BuildContext context) {
    final hub = StoreZenoScope.of(context);
    if (hub == null) return _button(0);
    return ListenableBuilder(
      listenable: Listenable.merge([hub, if (changes != null) changes!]),
      builder: (context, _) => _button(hub.briefFor(destination())?.needsOwner ?? 0),
    );
  }

  Widget _button(int waiting) => Semantics(
        button: true,
        label: 'Ask Zeno about this screen',
        hint: waiting > 0 ? '$waiting ${waiting == 1 ? 'thing needs' : 'things need'} you' : null,
        child: Tooltip(
          message: 'Ask Zeno',
          excludeFromSemantics: true,
          child: CcPressable(
            key: const Key('store-zeno-button'),
            onTap: onOpen,
            radius: 24,
            child: SizedBox.square(
              dimension: 48,
              child: Stack(alignment: Alignment.center, children: [
                Container(
                  width: 36,
                  height: 36,
                  padding: const EdgeInsets.all(2),
                  decoration: const BoxDecoration(shape: BoxShape.circle, gradient: CcGradients.zeno),
                  child: Container(
                    decoration: const BoxDecoration(shape: BoxShape.circle, color: CcColors.canvas),
                    padding: const EdgeInsets.all(1.5),
                    child: const ZenoAvatar(size: 29),
                  ),
                ),
                if (waiting > 0)
                  Positioned(
                    right: 6,
                    top: 7,
                    child: Container(
                      key: const Key('store-zeno-waiting'),
                      width: 11,
                      height: 11,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: CcColors.warning,
                        border: Border.all(color: CcColors.chrome, width: 2),
                      ),
                    ),
                  ),
              ]),
            ),
          ),
        ),
      );
}

// ── The brief on a destination ──────────────────────────────────────────────

/// One line from Zeno at the top of a destination, and the way into the
/// panel. Shows the first thing that needs the owner, else the headline.
class StoreZenoStrip extends StatelessWidget {
  const StoreZenoStrip({super.key, required this.brief, required this.onOpen});
  final StoreZenoBrief brief;
  final VoidCallback onOpen;

  @override
  Widget build(BuildContext context) {
    final first = brief.notes.where((n) => n.needsOwner).firstOrNull;
    final line = first?.title ?? brief.headline ?? brief.unavailable;
    if (line == null) return const SizedBox.shrink();
    final more = brief.notes.length - (first == null ? 0 : 1);
    return CcPanel(
      key: Key('zeno-strip-${brief.destination.name}'),
      accent: CcColors.violet,
      toneStrength: 0.7,
      padding: const EdgeInsets.fromLTRB(12, 10, 10, 10),
      onTap: onOpen,
      child: Row(children: [
        Container(
          padding: const EdgeInsets.all(1.5),
          decoration: const BoxDecoration(shape: BoxShape.circle, gradient: CcGradients.zeno),
          child: const ZenoAvatar(size: 30),
        ),
        const SizedBox(width: 11),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('ZENO', style: CcText.eyebrow.copyWith(color: CcColors.violetInk, fontSize: 9.5)),
            const SizedBox(height: 2),
            Text(line, maxLines: 2, overflow: TextOverflow.ellipsis,
                style: CcText.bodyStrong.copyWith(fontSize: 13)),
          ]),
        ),
        const SizedBox(width: 8),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
          decoration: BoxDecoration(
            color: CcColors.violet.withOpacity(0.16),
            borderRadius: BorderRadius.circular(CcRadius.pill),
          ),
          child: Text(more > 0 ? '+$more' : 'Ask',
              style: const TextStyle(color: CcColors.violetInk, fontSize: 12, fontWeight: FontWeight.w800)),
        ),
      ]),
    );
  }
}

/// Zeno in a destination's header where a whole strip would push the
/// content down: the face and how many things it has noticed here.
class StoreZenoChip extends StatelessWidget {
  const StoreZenoChip({super.key, required this.brief, required this.onOpen});
  final StoreZenoBrief brief;
  final VoidCallback onOpen;

  @override
  Widget build(BuildContext context) {
    final n = brief.notes.length;
    final needs = brief.needsOwner;
    return Semantics(
      button: true,
      label: n == 0 ? 'Ask Zeno' : 'Zeno noticed $n thing${n == 1 ? '' : 's'} here',
      excludeSemantics: true,
      child: CcPressable(
        key: Key('zeno-chip-${brief.destination.name}'),
        onTap: onOpen,
        radius: CcRadius.pill,
        child: Container(
          constraints: const BoxConstraints(minHeight: 40),
          padding: const EdgeInsets.fromLTRB(4, 4, 11, 4),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(CcRadius.pill),
            color: CcColors.violet.withOpacity(0.16),
            border: Border.all(color: CcColors.violet.withOpacity(0.45)),
          ),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            Container(
              padding: const EdgeInsets.all(1.2),
              decoration: const BoxDecoration(shape: BoxShape.circle, gradient: CcGradients.zeno),
              child: const ZenoAvatar(size: 26),
            ),
            const SizedBox(width: 7),
            Text(n == 0 ? 'Ask Zeno' : 'Zeno · $n',
                style: const TextStyle(color: CcColors.violetInk, fontSize: 12.5, fontWeight: FontWeight.w800)),
            if (needs > 0) ...[
              const SizedBox(width: 6),
              Container(
                width: 7,
                height: 7,
                decoration: const BoxDecoration(shape: BoxShape.circle, color: CcColors.warning),
              ),
            ],
          ]),
        ),
      ),
    );
  }
}

// ── The panel ───────────────────────────────────────────────────────────────

/// Zeno's panel for [brief]'s destination. [onAskMarketing] opens the
/// Marketing Studio's conversation (null on Marketing itself).
Future<void> showStoreZenoPanel(
  BuildContext context, {
  required StoreZenoBrief brief,
  VoidCallback? onAskMarketing,
}) {
  final session = ZenoSession.maybeOf(context);
  final navigator = Navigator.of(context);
  return showCcSheet<void>(
    context: context,
    builder: (sheet) => _ZenoPanel(
      brief: brief,
      onTalk: session == null
          ? null
          : () {
              Navigator.pop(sheet);
              unawaited(session.start(from: const Alignment(0.75, -0.85)));
            },
      onType: () {
        Navigator.pop(sheet);
        navigator.pushNamed('/zeno');
      },
      onAskMarketing: onAskMarketing == null
          ? null
          : () {
              Navigator.pop(sheet);
              onAskMarketing();
            },
    ),
  );
}

class _ZenoPanel extends StatelessWidget {
  const _ZenoPanel({
    required this.brief,
    required this.onTalk,
    required this.onType,
    required this.onAskMarketing,
  });

  final StoreZenoBrief brief;
  final VoidCallback? onTalk;
  final VoidCallback onType;
  final VoidCallback? onAskMarketing;

  void _run(BuildContext context, VoidCallback action) {
    Navigator.pop(context);
    // After the sheet has started closing: the action may open a sheet of
    // its own, or switch the destination under this one.
    WidgetsBinding.instance.addPostFrameCallback((_) => action());
  }

  @override
  Widget build(BuildContext context) {
    final notes = brief.notes;
    // Three kinds: what needs the owner, what Zeno suggests, and what is
    // going well - a suggestion is neither a problem nor a success.
    final needs = notes.where((n) => n.needsOwner).toList();
    final ideas = notes.where((n) => !n.needsOwner && n.tone != CcTone.success).toList();
    final good = notes.where((n) => n.tone == CcTone.success).toList();
    return ConstrainedBox(
      constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.86),
      child: ListView(
        key: const Key('store-zeno-panel'),
        shrinkWrap: true,
        padding: const EdgeInsets.fromLTRB(18, 14, 18, 20),
        children: [
          Row(children: [
            Container(
              padding: const EdgeInsets.all(2),
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                gradient: CcGradients.zeno,
                boxShadow: CcShadows.glow(CcColors.violet),
              ),
              child: Container(
                padding: const EdgeInsets.all(2),
                decoration: const BoxDecoration(shape: BoxShape.circle, color: CcColors.canvas),
                child: const ZenoAvatar(size: 44),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                const Text('Zeno', style: CcText.headline),
                const SizedBox(height: 2),
                Text('On your ${brief.destination.label}', style: CcText.caption),
              ]),
            ),
            IconButton(
              tooltip: 'Close',
              onPressed: () => Navigator.pop(context),
              icon: const Icon(Icons.close_rounded, color: CcColors.inkMuted),
            ),
          ]),
          if (brief.headline != null) ...[
            const SizedBox(height: 16),
            Text(brief.headline!, key: const Key('store-zeno-headline'), style: CcText.title.copyWith(height: 1.35)),
          ],
          if (brief.unavailable != null) ...[
            const SizedBox(height: 14),
            CcNotice(text: brief.unavailable!, icon: Icons.cloud_off_rounded),
          ],
          if (needs.isNotEmpty) ...[
            const SizedBox(height: 18),
            CcEyebrow(needs.length == 1 ? 'Needs you' : 'Needs you · ${needs.length}'),
            for (final n in needs) _note(context, n),
          ],
          if (ideas.isNotEmpty) ...[
            const SizedBox(height: 14),
            const CcEyebrow('Ideas'),
            for (final n in ideas) _note(context, n),
          ],
          if (good.isNotEmpty) ...[
            const SizedBox(height: 14),
            const CcEyebrow('Going well'),
            for (final n in good) _note(context, n),
          ],
          if (notes.isEmpty && brief.unavailable == null) ...[
            const SizedBox(height: 14),
            const CcNotice(
              icon: Icons.check_circle_outline_rounded,
              tone: CcTone.success,
              text: 'Nothing here needs you right now.',
            ),
          ],
          if (brief.asks.isNotEmpty) ...[
            const SizedBox(height: 18),
            const CcEyebrow('Ask about this'),
            for (final a in brief.asks)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: CcTile(
                  key: a.id == null ? null : Key('zeno-ask-${a.id}'),
                  onTap: () => _run(context, a.onTap),
                  padding: const EdgeInsets.fromLTRB(12, 12, 10, 12),
                  child: Row(children: [
                    Icon(a.icon, size: 17, color: CcColors.violetInk),
                    const SizedBox(width: 10),
                    Expanded(child: Text(a.label, style: CcText.bodyStrong.copyWith(fontSize: 13))),
                    const Icon(Icons.arrow_forward_rounded, size: 16, color: CcColors.inkMuted),
                  ]),
                ),
              ),
          ],
          const SizedBox(height: 14),
          const CcEyebrow('Talk it through'),
          Row(children: [
            if (onTalk != null) ...[
              Expanded(
                child: CcButton(
                  key: const Key('store-zeno-talk'),
                  label: 'Talk to Zeno',
                  icon: Icons.mic_rounded,
                  expand: true,
                  onPressed: onTalk,
                ),
              ),
              const SizedBox(width: 10),
            ],
            Expanded(
              child: CcButton(
                key: const Key('store-zeno-type'),
                label: 'Type to Zeno',
                icon: Icons.keyboard_rounded,
                kind: onTalk == null ? CcButtonKind.primary : CcButtonKind.secondary,
                expand: true,
                onPressed: onType,
              ),
            ),
          ]),
          if (onAskMarketing != null) ...[
            const SizedBox(height: 10),
            CcButton(
              key: const Key('store-zeno-marketing'),
              label: 'Plan a promotion with Zeno',
              icon: Icons.campaign_rounded,
              kind: CcButtonKind.tonal,
              tone: CcTone.brand,
              expand: true,
              onPressed: onAskMarketing,
            ),
          ],
          const SizedBox(height: 14),
          const Text(
            "Zeno works from what BROKA measured for your store. It doesn't see payments, which "
            'happen between you and your buyers.',
            style: TextStyle(color: CcColors.inkFaint, fontSize: 11.5, height: 1.45),
          ),
        ],
      ),
    );
  }

  Widget _note(BuildContext context, StoreZenoNote n) => Padding(
        padding: const EdgeInsets.only(bottom: 8),
        child: CcTile(
          key: n.id == null ? null : Key('zeno-note-${n.id}'),
          padding: const EdgeInsets.fromLTRB(4, 2, 8, 2),
          child: CcActionRow(
            icon: n.icon,
            title: n.title,
            body: n.detail,
            tone: n.tone,
            actionLabel: n.actionLabel,
            onTap: n.onAction == null ? null : () => _run(context, n.onAction!),
          ),
        ),
      );
}

/// Room at the foot of a destination for Zeno's voice pill, while it is
/// docked over the screen: the last row can still scroll clear of it.
class StoreZenoDockSpace extends StatelessWidget {
  const StoreZenoDockSpace({super.key});

  @override
  Widget build(BuildContext context) {
    final session = ZenoSession.maybeOf(context);
    if (session == null) return const SizedBox.shrink();
    return ListenableBuilder(
      listenable: session,
      builder: (context, _) => AnimatedContainer(
        duration: BrokaMotion.of(context, BrokaMotion.standard),
        curve: BrokaMotion.enter,
        height: session.docked && !session.pillAtTop ? 84 : 0,
      ),
    );
  }
}
