// Text Mode - Zeno, typed, over whatever screen is open (2026-12-11).
//
// The floating orb's other way in (zeno_launcher.dart): drawn by the
// session host above the Navigator, so the screen underneath stays mounted
// - its scroll position, its half-filled form - and nothing is pushed. It
// is the session's conversation (zeno_session.dart): the same turns
// (ZenoSession.send, POST /zeno/assistant/turn, the "assistant"
// conversation), the same saved transcript (ZenoChatStore), the same action
// cards with the same confirmations - a call still waits for a tap - and
// the same runner opening screens.
//
// Nothing here touches a microphone: Text Mode makes no voice controller.
// Its microphone button is a way into voice mode, asked for by a tap.
//
// 2026-12-12: a bar, not a panel. The first Text Mode was a panel three
// quarters of the screen high over a dimmed screen: a second Zeno tab, in
// the way of what the user had open. Now it is what the user pointed to
// on their phone - one floating bar (Zeno's face, "Ask Zeno anything…",
// send, the microphone, close) with Zeno's latest answer in a card above
// it, written out as it arrives - and it floats a little higher than the
// bottom navigation, not on it. A tap on the screen behind goes to the
// screen. Zeno opening a screen leaves the bar where it is and puts the
// keyboard away; an action that needs the user shows its card above the
// answer.
//
// 2026-12-13: Zeno speaks first - a short question about the page in
// front (zeno_screen_help.dart), with a few short answers to tap where
// they fit - instead of a card of fixed suggestions.
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../../main.dart' show BrokaColors;
import '../../../theme/motion.dart';
import '../../../widgets/zeno_avatar.dart';
import '../../../widgets/zeno_streaming_text.dart';
import '../../buy_agent/presentation/widgets/agent_hud.dart' show AgentWaves;
import '../../safe_payment/counterparty_details.dart' show TransactionRole;
import '../../safe_payment/transaction_preparation.dart' show openProviderFromLink, preparationRouteFor;
import '../domain/zeno_action.dart';
import '../zeno_session.dart';
import 'zeno_action_card.dart';

class ZenoTextChat extends StatefulWidget {
  const ZenoTextChat({super.key, required this.session});

  final ZenoSession session;

  /// Wider than this, the bar stops growing: a tablet gets a bar, not a
  /// screen-wide strip.
  static const maxWidth = 520.0;

  /// How far above the bottom navigation the bar floats, keyboard down:
  /// [lift] of the screen's height, between [minLift] and [maxLift].
  static const lift = 0.09;
  static const minLift = 40.0;
  static const maxLift = 110.0;

  /// The room a bottom navigation bar takes, under the bar.
  static const navigation = 78.0;

  @override
  State<ZenoTextChat> createState() => _ZenoTextChatState();
}

class _ZenoTextChatState extends State<ZenoTextChat> {
  final _text = TextEditingController();
  final _focus = FocusNode();
  bool _hasDraft = false;
  bool _wasShown = false;
  bool _wasChatting = false;

  /// Lines up to this id were on screen, or there before Text Mode opened:
  /// shown whole. A reply that arrives while it is open is written out.
  int _shownUpTo = 0;
  final Set<int> _writing = {};

  /// The answer the user put away (its line id; 0 is the greeting): hidden
  /// until Zeno says something new.
  int? _putAway;

  /// The whole conversation shown above the bar, not only the latest answer
  /// (2026-12-14: "add an option of expanding the conversation widget").
  bool _expanded = false;

  ZenoSession get _s => widget.session;

  @override
  void initState() {
    super.initState();
    _s.addListener(_onSession);
    _text.addListener(() {
      final has = _text.text.trim().isNotEmpty;
      if (has != _hasDraft && mounted) setState(() => _hasDraft = has);
    });
    _onSession();
  }

  @override
  void didUpdateWidget(ZenoTextChat old) {
    super.didUpdateWidget(old);
    if (!identical(old.session, _s)) {
      old.session.removeListener(_onSession);
      _s.addListener(_onSession);
    }
  }

  int get _newest => _s.lines.isEmpty ? 0 : _s.lines.map((l) => l.id).reduce(math.max);

  int? get _newestZeno => _s.lines.where((l) => l.live && l.fromZeno).lastOrNull?.id;

  /// Bookkeeping only - the session host rebuilds the bar as the session
  /// changes.
  void _onSession() {
    final shown = _s.textMode;
    final chatting = shown && _s.chatting;
    if (shown && !_wasShown) {
      _shownUpTo = _newest;
      _writing.clear();
      _putAway = null;
    }
    if (chatting && !_wasChatting) {
      // Voice refused for the day: what was said is ready to send.
      final draft = _s.takeDraft();
      if (draft != null && _text.text.trim().isEmpty) {
        _text.value = TextEditingValue(text: draft, selection: TextSelection.collapsed(offset: draft.length));
      }
      // The keyboard opens with it: Text Mode was opened to type in.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _s.textMode && _s.chatting) _focus.requestFocus();
      });
    } else if (!chatting && _wasChatting) {
      // Zeno opened a screen: the keyboard goes, and so does the answer over
      // it, so the screen can be seen (2026-12-14). Left up, "Open Kenya
      // Escrow" opened the preparation step underneath it and looked like
      // nothing had happened. The bar stays; the answer comes back with the
      // next one, or a tap on expand.
      _focus.unfocus();
      _putAway = _newestZeno;
      _expanded = false;
    }
    if (shown) {
      for (final line in _s.lines) {
        if (line.id > _shownUpTo && line.live && line.fromZeno) _writing.add(line.id);
      }
      _shownUpTo = math.max(_shownUpTo, _newest);
    }
    _wasShown = shown;
    _wasChatting = chatting;
  }

  @override
  void dispose() {
    _s.removeListener(_onSession);
    _text.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _submit([String? said]) {
    final text = (said ?? _text.text).trim();
    if (text.isEmpty || _s.thinking) return;
    if (said == null) _text.clear();
    // Typing over a screen Zeno opened: back to the conversation.
    if (!_s.chatting) unawaited(_s.expand());
    unawaited(_s.send(text));
  }

  /// The escrow walkthrough's link: the preparation step for that provider,
  /// through the same checks as the Zeno tab's - never the address itself.
  Future<void> _openLink(ZenoLink link) async {
    final nav = _s.routes.navigator;
    if (nav == null) return;
    _s.dock();
    // Already preparing this deal with this provider: it is in front, now
    // that the answer is out of the way - not a second copy on top of it.
    final id = link.providerId;
    if (id != null && _s.routes.page?.settings.name == preparationRouteFor(id)) return;
    await openProviderFromLink(
      nav.context,
      url: link.url,
      providerId: link.providerId,
      canonicalDomain: link.canonicalDomain,
      role: TransactionRole.fromWire(link.role),
    );
  }

  @override
  Widget build(BuildContext context) {
    final mq = MediaQuery.of(context);
    final shown = _s.textMode;
    final keyboard = mq.viewInsets.bottom;
    final lift = (mq.size.height * ZenoTextChat.lift).clamp(ZenoTextChat.minLift, ZenoTextChat.maxLift);
    // Clear of the keyboard when it is up; otherwise floating a little above
    // a bottom navigation bar rather than sitting on it.
    final bottom = keyboard > 0 ? keyboard + 10 : mq.padding.bottom + ZenoTextChat.navigation + lift;
    final room = math.max(0.0, mq.size.height - mq.padding.top - bottom - 64 - 24);
    final still = BrokaMotion.reduced(context);
    return Positioned(
      left: 12,
      right: 12,
      bottom: bottom,
      child: AnimatedSwitcher(
        duration: BrokaMotion.of(context, const Duration(milliseconds: 360)),
        switchInCurve: BrokaMotion.enter,
        switchOutCurve: BrokaMotion.exit,
        transitionBuilder: (child, a) => still
            ? child
            : FadeTransition(
                opacity: a,
                child: SlideTransition(
                  position: Tween(begin: const Offset(0, 0.25), end: Offset.zero).animate(a),
                  child: child,
                ),
              ),
        child: shown
            ? Center(
                key: const ValueKey('bar'),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: ZenoTextChat.maxWidth),
                  // Over a screen, outside its Scaffold: text and ink need
                  // a Material of their own.
                  child: Material(
                    type: MaterialType.transparency,
                    child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                      _above(room),
                      _bar(),
                    ]),
                  ),
                ),
              )
            : const SizedBox.shrink(key: ValueKey('none')),
      ),
    );
  }

  /// Over the bar: what still needs the user, then Zeno's latest answer.
  Widget _above(double room) {
    final card = _card();
    final reply = _expanded ? _history(room) : _reply();
    final children = <Widget>[
      if (card != null)
        ConstrainedBox(
          key: ObjectKey(_s.action),
          constraints: BoxConstraints(maxHeight: room * 0.55),
          child: card,
        ),
      if (card != null && reply != null) const SizedBox(height: 8),
      if (reply != null)
        ConstrainedBox(
          constraints: BoxConstraints(
              maxHeight: _expanded
                  ? room * (card == null ? 0.82 : 0.45)
                  : math.min(room * (card == null ? 0.7 : 0.4), 300)),
          child: reply,
        ),
      if (card != null || reply != null) const SizedBox(height: 8),
      // Put away, the conversation is a tap away.
      if (reply == null && card == null && _s.lines.any((l) => l.live)) ...[
        Align(
          alignment: Alignment.centerRight,
          child: _ExpandChip(onTap: () => setState(() {
            _expanded = true;
            _putAway = null;
          })),
        ),
        const SizedBox(height: 6),
      ],
    ];
    return AnimatedSize(
      duration: BrokaMotion.of(context, BrokaMotion.standard),
      curve: BrokaMotion.enter,
      alignment: Alignment.bottomCenter,
      child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: children),
    );
  }

  /// What Zeno is doing, or asking to do. Over a screen Zeno opened, only
  /// what still needs the user - a call to confirm, a person to pick, a
  /// guide's steps: the screen that opened is its own confirmation.
  Widget? _card() {
    final action = _s.action;
    final phase = _s.phase;
    if (action == null || phase == null || phase == ZenoActionPhase.dismissed) return null;
    final guide = action.type == ZenoActionType.guide;
    final asks = action.type == ZenoActionType.call || action.choices.isNotEmpty;
    if (!_s.chatting && !guide && !(asks && phase == ZenoActionPhase.pending)) return null;
    return ZenoActionCard(
      action: action,
      phase: phase,
      // The same callbacks as the pill's and voice mode's: a call is
      // placed only from its Call button, through the session.
      onConfirm: action.type == ZenoActionType.call ? _s.confirmCall : _s.runAction,
      onDismiss: _s.dismissAction,
      onChoose: _s.choose,
      onStep: _s.openStep,
      visited: _s.guideVisited,
      folded: _s.guideFolded,
      onFold: _s.foldGuide,
    );
  }

  /// Zeno's latest answer in this Text Mode - or, before there is one, its
  /// greeting - with the replies it offers to tap.
  Widget? _reply() {
    final live = _s.lines.where((l) => l.live);
    if (_s.thinking) {
      return const _ReplyCard(
        key: ValueKey('thinking'),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          AgentWaves(width: 34, height: 14),
          SizedBox(width: 10),
          Flexible(
            child: Text('Zeno is thinking…',
                style: TextStyle(color: BrokaColors.textMid, fontSize: 14, fontWeight: FontWeight.w600)),
          ),
        ]),
      );
    }
    final lastZeno = live.where((l) => l.fromZeno).lastOrNull;
    final id = lastZeno?.id ?? 0;
    if (_putAway == id) return null;
    // Zeno opens every Text Mode with a line of its own (ZenoSession._greet),
    // so there is always one once it is up.
    if (lastZeno == null) return null;
    final writing = _writing.contains(lastZeno.id);
    final chips = writing ? const <String>[] : _s.suggestions;
    final link = writing ? null : _s.link;
    return _ReplyCard(
      key: ValueKey(lastZeno.id),
      onHide: () => setState(() => _putAway = lastZeno.id),
      onExpand: () => setState(() => _expanded = true),
      child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
        Flexible(
          child: SingleChildScrollView(
            reverse: writing,
            child: ZenoStreamingText(
              lastZeno.text,
              style: const TextStyle(color: BrokaColors.textHigh, fontSize: 14.5, height: 1.42),
              animate: writing,
              onDone: () {
                if (mounted) setState(() => _writing.remove(lastZeno.id));
              },
            ),
          ),
        ),
        if (lastZeno.retry != null) ...[
          const SizedBox(height: 8),
          OutlinedButton.icon(
            key: const Key('zeno-text-retry'),
            onPressed: () => unawaited(_s.retry(lastZeno)),
            icon: const Icon(Icons.refresh_rounded, size: 16),
            label: const Text('Try again'),
            style: OutlinedButton.styleFrom(
              foregroundColor: BrokaColors.textHigh,
              side: BorderSide(color: BrokaColors.neonBlue.withOpacity(0.5)),
              shape: const StadiumBorder(),
              visualDensity: VisualDensity.compact,
            ),
          ),
        ],
        if (chips.isNotEmpty || link != null) ...[
          const SizedBox(height: 8),
          SizedBox(
            height: 34,
            child: ListView(
              key: const Key('zeno-text-chips'),
              scrollDirection: Axis.horizontal,
              children: [
                if (link != null) _LinkChip(link: link, onTap: () => unawaited(_openLink(link))),
                for (final text in chips) _Chip(text: text, onTap: () => _submit(text)),
              ],
            ),
          ),
        ],
      ]),
    );
  }

  /// The whole conversation, newest at the bottom, with what Zeno offers
  /// to tap under its newest answer - and a button to fold it back.
  Widget _history(double room) {
    final lines = _s.lines.where((l) => l.text.trim().isNotEmpty).toList();
    final last = lines.lastOrNull;
    final writingLast = last != null && _writing.contains(last.id);
    final chips = _s.thinking || writingLast || last == null || !last.fromZeno ? const <String>[] : _s.suggestions;
    final link = _s.thinking || writingLast || last == null || !last.fromZeno ? null : _s.link;
    return Container(
      key: const Key('zeno-text-history'),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(20),
        color: const Color(0xF70D142A),
        border: Border.all(color: BrokaColors.neonBlue.withOpacity(0.45)),
        boxShadow: [
          BoxShadow(color: Colors.black.withOpacity(0.4), blurRadius: 20, offset: const Offset(0, 6)),
          BoxShadow(color: BrokaColors.neonPurple.withOpacity(0.16), blurRadius: 18),
        ],
      ),
      child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 6, 4, 0),
          child: Row(children: [
            const Expanded(
              child: Text('Your conversation with Zeno',
                  style: TextStyle(color: BrokaColors.textMid, fontSize: 12.5, fontWeight: FontWeight.w700)),
            ),
            IconButton(
              key: const Key('zeno-text-collapse'),
              tooltip: 'Show less',
              visualDensity: VisualDensity.compact,
              onPressed: () => setState(() => _expanded = false),
              icon: const Icon(Icons.close_fullscreen_rounded, size: 18, color: BrokaColors.textHigh),
            ),
          ]),
        ),
        Flexible(
          child: ListView(
            reverse: true,
            shrinkWrap: true,
            padding: const EdgeInsets.fromLTRB(12, 4, 12, 10),
            children: [
              if (_s.thinking)
                const Padding(
                  padding: EdgeInsets.only(top: 6),
                  child: Row(children: [AgentWaves(width: 34, height: 14)]),
                ),
              if (chips.isNotEmpty || link != null)
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Wrap(spacing: 8, runSpacing: 8, children: [
                    if (link != null) _LinkChip(link: link, onTap: () => unawaited(_openLink(link))),
                    for (final text in chips) _Chip(text: text, onTap: () => _submit(text)),
                  ]),
                ),
              for (final line in lines.reversed)
                _Line(
                  key: ValueKey('line-${line.id}'),
                  line: line,
                  // Only the newest answer is still being written out; an
                  // older one shows whole.
                  writing: identical(line, last) && _writing.contains(line.id),
                  onWritten: () {
                    if (mounted) setState(() => _writing.remove(line.id));
                  },
                ),
            ],
          ),
        ),
      ]),
    );
  }

  /// The bar: Zeno's face, the field, send, the microphone, close.
  Widget _bar() {
    final canSend = _hasDraft && !_s.thinking;
    final voiceLeft = !_s.voiceUsedUp;
    return Semantics(
      container: true,
      label: 'Zeno, text chat',
      child: DecoratedBox(
        key: const Key('zeno-text-chat'),
        // A hairline of Zeno's violet to blue round dark glass.
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(32),
          gradient: LinearGradient(colors: [
            BrokaColors.neonPurple.withOpacity(0.85),
            BrokaColors.neonBlue.withOpacity(0.6),
            BrokaColors.neonCyan.withOpacity(0.45),
          ]),
          boxShadow: [
            BoxShadow(color: Colors.black.withOpacity(0.45), blurRadius: 22, offset: const Offset(0, 8)),
            BoxShadow(color: BrokaColors.neonPurple.withOpacity(0.25), blurRadius: 20),
          ],
        ),
        child: Container(
          margin: const EdgeInsets.all(1.2),
          padding: const EdgeInsets.fromLTRB(6, 6, 4, 6),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(31),
            gradient: const LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [Color(0xF5121A36), Color(0xF5080C1C)],
            ),
          ),
          child: Row(crossAxisAlignment: CrossAxisAlignment.center, children: [
            SizedBox.square(
              dimension: 44,
              child: Stack(clipBehavior: Clip.none, children: [
                const ZenoAvatar(size: 44, glow: true),
                Positioned(
                  right: -1,
                  bottom: 0,
                  child: Container(
                    width: 11,
                    height: 11,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: BrokaColors.neonGreen,
                      border: Border.all(color: const Color(0xFF0B1022), width: 2),
                      boxShadow: [BoxShadow(color: BrokaColors.neonGreen.withOpacity(0.6), blurRadius: 6)],
                    ),
                  ),
                ),
              ]),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: TextField(
                key: const Key('zeno-text-field'),
                controller: _text,
                focusNode: _focus,
                minLines: 1,
                maxLines: 3,
                textCapitalization: TextCapitalization.sentences,
                textInputAction: TextInputAction.send,
                onSubmitted: (_) => _submit(),
                // Over a screen Zeno opened: a tap to type is back to the
                // conversation.
                onTap: () {
                  if (!_s.chatting) unawaited(_s.expand());
                },
                style: const TextStyle(color: BrokaColors.textHigh, fontSize: 15.5, height: 1.3),
                cursorColor: BrokaColors.neonCyan,
                decoration: const InputDecoration(
                  isDense: true,
                  filled: false,
                  hintText: 'Ask Zeno anything…',
                  // One line on the narrowest phone: the buttons beside it
                  // leave a 360dp screen little room.
                  hintMaxLines: 1,
                  hintStyle: TextStyle(color: BrokaColors.textMid, fontSize: 15, overflow: TextOverflow.ellipsis),
                  border: InputBorder.none,
                  enabledBorder: InputBorder.none,
                  focusedBorder: InputBorder.none,
                  contentPadding: EdgeInsets.symmetric(vertical: 10),
                ),
              ),
            ),
            const SizedBox(width: 6),
            Semantics(
              button: true,
              enabled: canSend,
              label: 'Send to Zeno',
              child: Tooltip(
                message: 'Send to Zeno',
                child: GestureDetector(
                  key: const Key('zeno-text-send'),
                  // Always listening: a tap in the same frame as the last
                  // keystroke still sends. _submit ignores an empty field.
                  onTap: _submit,
                  child: AnimatedOpacity(
                    duration: BrokaMotion.of(context, BrokaMotion.instant),
                    opacity: canSend || _s.thinking ? 1 : 0.5,
                    child: Container(
                      width: 44,
                      height: 44,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        gradient: const LinearGradient(
                          begin: Alignment.topLeft,
                          end: Alignment.bottomRight,
                          colors: [BrokaColors.neonPurple, BrokaColors.neonBlue],
                        ),
                        boxShadow: [BoxShadow(color: BrokaColors.neonBlue.withOpacity(0.35), blurRadius: 12)],
                      ),
                      child: _s.thinking
                          ? const Center(
                              child: SizedBox(
                                  width: 18,
                                  height: 18,
                                  child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white)))
                          : const Icon(Icons.arrow_upward_rounded, color: Colors.white, size: 22),
                    ),
                  ),
                ),
              ),
            ),
            // Into voice mode, by a tap - not while today's voice is used.
            if (voiceLeft)
              _BarButton(
                key: const Key('zeno-text-mic'),
                icon: Icons.mic_rounded,
                tooltip: 'Talk to Zeno',
                onTap: () => unawaited(_s.start(from: Alignment.bottomCenter)),
              ),
            _BarButton(
              key: const Key('zeno-text-close'),
              icon: Icons.close_rounded,
              tooltip: 'Close chat',
              onTap: _s.end,
            ),
          ]),
        ),
      ),
    );
  }
}

/// Zeno's answer over the bar: dark glass with a blue edge, and a button
/// to put it away.
class _ReplyCard extends StatelessWidget {
  const _ReplyCard({super.key, required this.child, this.onHide, this.onExpand});

  final Widget child;
  final VoidCallback? onHide;

  /// Shows the whole conversation instead.
  final VoidCallback? onExpand;

  @override
  Widget build(BuildContext context) => Container(
        key: const Key('zeno-text-reply'),
        padding: EdgeInsets.fromLTRB(16, 12, onHide == null ? 16 : 4, 12),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(20),
          color: const Color(0xF5101830),
          border: Border.all(color: BrokaColors.neonBlue.withOpacity(0.45)),
          boxShadow: [
            BoxShadow(color: Colors.black.withOpacity(0.35), blurRadius: 18, offset: const Offset(0, 6)),
            BoxShadow(color: BrokaColors.neonBlue.withOpacity(0.18), blurRadius: 16),
          ],
        ),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Expanded(child: child),
          if (onExpand != null)
            IconButton(
              key: const Key('zeno-text-expand'),
              tooltip: 'Show the whole conversation',
              visualDensity: VisualDensity.compact,
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints.tightFor(width: 32, height: 28),
              onPressed: onExpand,
              icon: const Icon(Icons.open_in_full_rounded, size: 16, color: BrokaColors.textMid),
            ),
          if (onHide != null)
            IconButton(
              key: const Key('zeno-text-hide'),
              tooltip: 'Hide',
              visualDensity: VisualDensity.compact,
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints.tightFor(width: 32, height: 28),
              onPressed: onHide,
              icon: const Icon(Icons.close_rounded, size: 18, color: BrokaColors.textMid),
            ),
        ]),
      );
}

class _Chip extends StatelessWidget {
  const _Chip({required this.text, required this.onTap});

  final String text;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(right: 8),
        child: Material(
          color: BrokaColors.bgCard.withOpacity(0.9),
          shape: StadiumBorder(side: BorderSide(color: BrokaColors.neonBlue.withOpacity(0.4))),
          child: InkWell(
            customBorder: const StadiumBorder(),
            // Sent exactly as if typed.
            onTap: onTap,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 8),
              child: Center(
                widthFactor: 1,
                heightFactor: 1,
                child: Text(text,
                    style: const TextStyle(color: BrokaColors.textHigh, fontSize: 12.5, fontWeight: FontWeight.w600)),
              ),
            ),
          ),
        ),
      );
}

class _LinkChip extends StatelessWidget {
  const _LinkChip({required this.link, required this.onTap});

  final ZenoLink link;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(right: 8),
        child: DecoratedBox(
          decoration: BoxDecoration(
            gradient: const LinearGradient(colors: [BrokaColors.neonGreen, BrokaColors.neonCyan]),
            borderRadius: BorderRadius.circular(17),
          ),
          child: InkWell(
            borderRadius: BorderRadius.circular(17),
            onTap: onTap,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14),
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                Text(link.label,
                    style: const TextStyle(color: BrokaColors.bg, fontSize: 12.5, fontWeight: FontWeight.w800)),
                const SizedBox(width: 6),
                const Icon(Icons.open_in_new_rounded, size: 15, color: BrokaColors.bg),
              ]),
            ),
          ),
        ),
      );
}

class _BarButton extends StatelessWidget {
  const _BarButton({super.key, required this.icon, required this.tooltip, required this.onTap});

  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Tooltip(
        message: tooltip,
        child: InkResponse(
          onTap: onTap,
          radius: 22,
          child: SizedBox(
            width: 38,
            height: 44,
            child: Icon(icon, size: 22, color: BrokaColors.textHigh),
          ),
        ),
      );
}


/// One message in the expanded conversation: Zeno's on the left in glass,
/// the user's on the right in Zeno's violet.
class _Line extends StatelessWidget {
  const _Line({super.key, required this.line, required this.writing, required this.onWritten});

  final ZenoChatLine line;
  final bool writing;
  final VoidCallback onWritten;

  @override
  Widget build(BuildContext context) {
    final mine = !line.fromZeno;
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Align(
        alignment: mine ? Alignment.centerRight : Alignment.centerLeft,
        child: ConstrainedBox(
          constraints: BoxConstraints(maxWidth: MediaQuery.sizeOf(context).width * 0.72),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(16),
              gradient: mine
                  ? const LinearGradient(colors: [BrokaColors.neonPurple, BrokaColors.neonBlue])
                  : null,
              color: mine ? null : const Color(0xFF152040),
              border: mine ? null : Border.all(color: BrokaColors.border),
            ),
            child: mine
                ? Text(line.text, style: const TextStyle(color: Colors.white, fontSize: 14, height: 1.38))
                : ZenoStreamingText(
                    line.text,
                    style: const TextStyle(color: BrokaColors.textHigh, fontSize: 14, height: 1.38),
                    animate: writing,
                    onDone: onWritten,
                  ),
          ),
        ),
      ),
    );
  }
}

/// "Show conversation": the way back to everything said, once the answer is
/// put away.
class _ExpandChip extends StatelessWidget {
  const _ExpandChip({required this.onTap});

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Material(
        color: const Color(0xF0101830),
        shape: StadiumBorder(side: BorderSide(color: BrokaColors.neonBlue.withOpacity(0.45))),
        child: InkWell(
          key: const Key('zeno-text-show-conversation'),
          customBorder: const StadiumBorder(),
          onTap: onTap,
          child: const Padding(
            padding: EdgeInsets.symmetric(horizontal: 12, vertical: 7),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              Icon(Icons.forum_rounded, size: 15, color: BrokaColors.neonCyan),
              SizedBox(width: 6),
              Text('Show conversation',
                  style: TextStyle(color: BrokaColors.textHigh, fontSize: 12.5, fontWeight: FontWeight.w700)),
            ]),
          ),
        ),
      );
}
