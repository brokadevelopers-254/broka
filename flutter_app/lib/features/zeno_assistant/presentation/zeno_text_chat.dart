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
// answer. The greeting is a short one, different each time
// (zeno_greetings.dart), not the Zeno tab's paragraph.
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../../main.dart' show BrokaColors;
import '../../../services/api_service.dart';
import '../../../theme/motion.dart';
import '../../../widgets/zeno_avatar.dart';
import '../../../widgets/zeno_streaming_text.dart';
import '../../buy_agent/presentation/widgets/agent_hud.dart' show AgentWaves;
import '../../safe_payment/counterparty_details.dart' show TransactionRole;
import '../../safe_payment/transaction_preparation.dart' show openProviderFromLink;
import '../domain/zeno_action.dart';
import '../zeno_greetings.dart';
import '../zeno_screen_help.dart';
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

  /// Zeno's hello for this Text Mode, fixed while it is open.
  ZenoGreeting? _greeting;

  /// Lines up to this id were on screen, or there before Text Mode opened:
  /// shown whole. A reply that arrives while it is open is written out.
  int _shownUpTo = 0;
  final Set<int> _writing = {};

  /// The answer the user put away (its line id; 0 is the greeting): hidden
  /// until Zeno says something new.
  int? _putAway;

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

  static String get _firstName {
    final name = ApiService.currentUserName?.trim() ?? '';
    return name.isEmpty ? '' : name.split(RegExp(r'\s+')).first;
  }

  /// Bookkeeping only - the session host rebuilds the bar as the session
  /// changes.
  void _onSession() {
    final shown = _s.textMode;
    final chatting = shown && _s.chatting;
    if (shown && !_wasShown) {
      _shownUpTo = _newest;
      _writing.clear();
      _putAway = null;
      _greeting = ZenoGreetings.next(voice: false, firstName: _firstName, language: ApiService.currentUserLanguage);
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
      // Zeno opened a screen: the keyboard goes, so the screen can be seen.
      _focus.unfocus();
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
    final reply = _reply();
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
          constraints: BoxConstraints(maxHeight: math.min(room * (card == null ? 0.7 : 0.4), 300)),
          child: reply,
        ),
      if (card != null || reply != null) const SizedBox(height: 8),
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
    if (lastZeno == null) {
      final g = _greeting;
      // The greeting opens a conversation; once the user has spoken, it
      // has done its job.
      if (g == null || _s.restoring || live.isNotEmpty) return null;
      // On Home or Escrow Services: what Zeno can do there, and replies to
      // tap - for the page in front now, not the one Text Mode opened on.
      final help = ZenoScreenHelp.of(_s.screenContext);
      if (help != null) {
        return _ReplyCard(
          key: ValueKey('intro:${help.heading}'),
          onHide: () => setState(() => _putAway = 0),
          // Scrolls on a short screen, or with the keyboard up.
          child: SingleChildScrollView(
              child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(help.heading,
                key: const Key('zeno-text-intro'),
                style: const TextStyle(color: BrokaColors.textHigh, fontSize: 15.5, fontWeight: FontWeight.w800)),
            const SizedBox(height: 3),
            Text(help.body, style: const TextStyle(color: BrokaColors.textMid, fontSize: 13.5, height: 1.4)),
            const SizedBox(height: 10),
            Wrap(
              key: const Key('zeno-text-chips'),
              spacing: 8,
              runSpacing: 8,
              children: [for (final text in help.suggestions) _Chip(text: text, onTap: () => _submit(text))],
            ),
          ])),
        );
      }
      return _ReplyCard(
        key: const ValueKey('greeting'),
        onHide: () => setState(() => _putAway = 0),
        child: Text.rich(TextSpan(children: [
          TextSpan(text: '${g.line} ', style: const TextStyle(color: BrokaColors.textHigh, fontWeight: FontWeight.w700)),
          TextSpan(text: g.ask, style: const TextStyle(color: Color(0xFFB79CFF), fontWeight: FontWeight.w700)),
        ]), style: const TextStyle(fontSize: 15, height: 1.4)),
      );
    }
    final writing = _writing.contains(lastZeno.id);
    final chips = writing ? const <String>[] : _s.suggestions;
    final link = writing ? null : _s.link;
    return _ReplyCard(
      key: ValueKey(lastZeno.id),
      onHide: () => setState(() => _putAway = lastZeno.id),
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
  const _ReplyCard({super.key, required this.child, this.onHide});

  final Widget child;
  final VoidCallback? onHide;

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
