// Text Mode - Zeno's conversation, typed, over whatever screen is open
// (2026-12-11).
//
// The floating orb's other way in (zeno_launcher.dart): not the Zeno tab
// pushed over the screen, but a panel drawn by the session host above the
// Navigator, so the screen underneath stays mounted - its scroll position,
// its half-filled form - and is exactly where it was when the panel goes.
// It is the session's conversation (zeno_session.dart): the same turns
// (ZenoSession.send, POST /zeno/assistant/turn, the "assistant"
// conversation), the same saved transcript (ZenoChatStore), the same action
// cards with the same confirmations - a call still waits for a tap - and
// the same runner opening screens. Zeno opening one minimises the panel into
// its pill, so it does not sit over the screen it opened.
//
// Nothing here touches a microphone: Text Mode makes no voice controller.
//
// Its parts are the Zeno tab's: the bubbles and their gradient
// (chat_parts.dart), replies written out word by word
// (zeno_streaming_text.dart), the thinking waves, the greeting and the
// openers (ZenoScreen.assistantWelcome, .assistantSuggestions).
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../../main.dart' show BrokaColors;
import '../../../screens/zeno_screen.dart' show ZenoScreen;
import '../../../services/api_service.dart';
import '../../../theme/motion.dart';
import '../../../widgets/chat_parts.dart';
import '../../../widgets/zeno_avatar.dart';
import '../../../widgets/zeno_streaming_text.dart';
import '../../safe_payment/counterparty_details.dart' show TransactionRole;
import '../../safe_payment/transaction_preparation.dart' show openProviderFromLink;
import '../domain/zeno_action.dart';
import '../zeno_session.dart';
import 'zeno_action_card.dart';
import 'zeno_back_guard.dart';

class ZenoTextChat extends StatefulWidget {
  const ZenoTextChat({super.key, required this.session});

  final ZenoSession session;

  /// The panel's share of the phone's height, keyboard down.
  static const heightShare = 0.72;

  /// Wider than this, the panel stops growing: a tablet gets a panel, not a
  /// screen-wide sheet.
  static const maxWidth = 560.0;

  @override
  State<ZenoTextChat> createState() => _ZenoTextChatState();
}

class _ZenoTextChatState extends State<ZenoTextChat> {
  final _text = TextEditingController();
  final _focus = FocusNode();
  bool _hasDraft = false;
  bool _focused = false;
  bool _wasOpen = false;

  /// Lines up to this id were on screen, or there before the panel opened:
  /// they are shown whole. A reply that arrives while the panel is open is
  /// written out as the Zeno tab writes its replies.
  int _shownUpTo = 0;
  final Set<int> _writing = {};

  ZenoSession get _s => widget.session;

  @override
  void initState() {
    super.initState();
    _s.addListener(_onSession);
    _text.addListener(() {
      final has = _text.text.trim().isNotEmpty;
      if (has != _hasDraft && mounted) setState(() => _hasDraft = has);
    });
    _focus.addListener(() {
      if (mounted && _focus.hasFocus != _focused) setState(() => _focused = _focus.hasFocus);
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

  /// Bookkeeping only - the session host rebuilds the panel as the session
  /// changes.
  void _onSession() {
    final open = _s.chatting;
    if (open && !_wasOpen) {
      _shownUpTo = _newest;
      _writing.clear();
      // Voice refused for the day: what was said is ready to send.
      final draft = _s.takeDraft();
      if (draft != null && _text.text.trim().isEmpty) {
        _text.value = TextEditingValue(text: draft, selection: TextSelection.collapsed(offset: draft.length));
      }
      // The keyboard opens with the panel: it was opened to type in.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _s.chatting) _focus.requestFocus();
      });
    } else if (!open && _wasOpen) {
      _focus.unfocus();
    }
    if (open) {
      for (final line in _s.lines) {
        if (line.id > _shownUpTo && line.live && line.fromZeno) _writing.add(line.id);
      }
      _shownUpTo = math.max(_shownUpTo, _newest);
    }
    _wasOpen = open;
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
    final open = _s.chatting;
    final keyboard = mq.viewInsets.bottom;
    final bottom = (keyboard > 0 ? keyboard : mq.padding.bottom) + 8;
    // About three quarters of the phone, and never more than the room left
    // above the keyboard.
    final resting = (mq.size.height - mq.padding.top - mq.padding.bottom) * ZenoTextChat.heightShare;
    final room = mq.size.height - mq.padding.top - bottom - 12;
    final height = math.max(0.0, math.min(resting, room));
    final still = BrokaMotion.reduced(context);
    return ZenoBackGuard(
      session: _s,
      active: open,
      // Back puts the panel away, not the screen under it.
      onBack: _s.dock,
      child: Stack(children: [
        Positioned.fill(
          child: IgnorePointer(
            ignoring: !open,
            child: AnimatedOpacity(
              duration: BrokaMotion.of(context, BrokaMotion.standard),
              opacity: open ? 1 : 0,
              child: GestureDetector(
                key: const Key('zeno-text-scrim'),
                behavior: HitTestBehavior.opaque,
                // A tap on the screen above: the panel steps aside into its
                // pill, the conversation kept.
                onTap: _s.dock,
                child: const ColoredBox(color: Color(0x9903040A)),
              ),
            ),
          ),
        ),
        Positioned(
          left: 0,
          right: 0,
          bottom: bottom,
          child: AnimatedSwitcher(
            duration: BrokaMotion.of(context, const Duration(milliseconds: 380)),
            switchInCurve: BrokaMotion.enter,
            switchOutCurve: BrokaMotion.exit,
            transitionBuilder: (child, a) => still
                ? child
                : FadeTransition(
                    opacity: a,
                    child: SlideTransition(
                      position: Tween(begin: const Offset(0, 0.12), end: Offset.zero).animate(a),
                      child: child,
                    ),
                  ),
            child: open
                ? Center(
                    key: const ValueKey('panel'),
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: ZenoTextChat.maxWidth),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 10),
                        child: SizedBox(height: height, child: _panel(height)),
                      ),
                    ),
                  )
                : const SizedBox.shrink(key: ValueKey('none')),
          ),
        ),
      ]),
    );
  }

  Widget _panel(double height) {
    // Landscape with the keyboard up: the header gives up its height first.
    final tight = height < 300;
    return Semantics(
      container: true,
      label: 'Zeno, text chat',
      child: Material(
        key: const Key('zeno-text-chat'),
        type: MaterialType.transparency,
        child: DecoratedBox(
          // A hairline of Zeno's violet to blue round dark glass.
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(28),
            gradient: LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: [
                BrokaColors.neonPurple.withOpacity(0.7),
                BrokaColors.neonBlue.withOpacity(0.45),
                BrokaColors.neonCyan.withOpacity(0.25),
              ],
            ),
            boxShadow: [
              BoxShadow(color: Colors.black.withOpacity(0.5), blurRadius: 30, offset: const Offset(0, 12)),
              BoxShadow(color: BrokaColors.neonPurple.withOpacity(0.18), blurRadius: 28),
            ],
          ),
          child: Container(
            margin: const EdgeInsets.all(1),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(27),
              gradient: const LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [Color(0xFA111833), Color(0xFA070B18)],
              ),
            ),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(27),
              child: Column(children: [
                _Header(tight: tight, onMinimize: _s.dock, onClose: _s.end),
                Container(height: 1, color: BrokaColors.border.withOpacity(0.7)),
                Expanded(child: _messages()),
                if (!tight) _chips(),
                _composer(),
              ]),
            ),
          ),
        ),
      ),
    );
  }

  /// The conversation, newest at the bottom: what was saved, this
  /// session's turns, and while Zeno works, its thinking waves.
  Widget _messages() {
    final lines = _s.lines;
    final items = <Widget>[];
    if (lines.isEmpty && !_s.restoring) {
      final name = ApiService.currentUserName?.trim() ?? '';
      items.add(_Bubble(
        key: const ValueKey('welcome'),
        fromZeno: true,
        text: ZenoScreen.assistantWelcome(
            firstName: name.isEmpty ? '' : name.split(RegExp(r'\s+')).first,
            language: ApiService.currentUserLanguage),
      ));
    }
    final lastZeno = lines.lastWhereOrNull((l) => l.fromZeno);
    for (final line in lines) {
      final writing = _writing.contains(line.id);
      items.add(_Bubble(
        key: ValueKey(line.id),
        fromZeno: line.fromZeno,
        text: line.text,
        stream: writing,
        onWritten: () {
          if (mounted) setState(() => _writing.remove(line.id));
        },
      ));
      final isLast = identical(line, lines.last);
      if (line.retry != null && isLast && !_s.thinking) {
        items.add(_RetryButton(key: const ValueKey('retry'), onTap: () => unawaited(_s.retry(line))));
      }
      // What Zeno is doing, or asking to do - after it has said so.
      if (identical(line, lastZeno) && !writing) {
        final card = _card();
        if (card != null) items.add(card);
      }
    }
    if (_s.thinking) {
      items.add(const Padding(
        key: ValueKey('thinking'),
        padding: EdgeInsets.only(bottom: 10),
        child: Align(alignment: Alignment.centerLeft, child: ZenoTypingBubble()),
      ));
    }
    final keys = [for (final w in items) w.key];
    return ListView.custom(
      key: const Key('zeno-text-messages'),
      // Newest at the bottom, where the eye and the keyboard are.
      reverse: true,
      keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 6),
      childrenDelegate: SliverChildBuilderDelegate(
        (_, i) => items[items.length - 1 - i],
        childCount: items.length,
        // Each bubble keeps its place in the tree as the ones after it come
        // and go: a reply being written out is not started over when the
        // next message is sent under it.
        findChildIndexCallback: (key) {
          final i = keys.indexOf(key);
          return i < 0 ? null : items.length - 1 - i;
        },
      ),
    );
  }

  Widget? _card() {
    final action = _s.action;
    final phase = _s.phase;
    if (action == null || phase == null || phase == ZenoActionPhase.dismissed) return null;
    return Padding(
      key: ObjectKey(action),
      padding: const EdgeInsets.only(left: 32, bottom: 12),
      child: ZenoActionCard(
        action: action,
        phase: phase,
        // The same callbacks as the pill's and voice mode's: a call is
        // placed only from its Call button, through the session.
        onConfirm: action.type == ZenoActionType.call ? _s.confirmCall : _s.runAction,
        onDismiss: _s.dismissAction,
        onChoose: _s.choose,
        onStep: _s.openStep,
        visited: _s.guideVisited,
      ),
    );
  }

  /// Under Zeno's newest reply, the replies it offers to tap and its link
  /// - or, before anything is asked, the Zeno tab's openers.
  Widget _chips() {
    final lines = _s.lines;
    final last = lines.lastOrNull;
    final List<(String?, String)> chips;
    ZenoLink? link;
    if (lines.isEmpty) {
      if (_s.restoring) return const SizedBox.shrink();
      chips = [for (final (emoji, text) in ZenoScreen.assistantSuggestions) (emoji, text)];
    } else if (last != null && last.fromZeno && !_s.thinking && !_writing.contains(last.id)) {
      chips = [for (final s in _s.suggestions) (null, s)];
      link = _s.link;
    } else {
      chips = const [];
    }
    if (chips.isEmpty && link == null) return const SizedBox.shrink();
    return SizedBox(
      height: 46,
      child: ListView(
        key: const Key('zeno-text-chips'),
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.fromLTRB(12, 4, 12, 6),
        children: [
          if (link != null)
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: const LinearGradient(colors: [BrokaColors.neonGreen, BrokaColors.neonCyan]),
                  borderRadius: BorderRadius.circular(20),
                ),
                child: InkWell(
                  borderRadius: BorderRadius.circular(20),
                  onTap: () => unawaited(_openLink(link!)),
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
            ),
          for (final (emoji, text) in chips)
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: Material(
                color: BrokaColors.bgCard.withOpacity(0.9),
                shape: StadiumBorder(side: BorderSide(color: BrokaColors.neonBlue.withOpacity(0.4))),
                child: InkWell(
                  customBorder: const StadiumBorder(),
                  // Sent exactly as if typed.
                  onTap: () => _submit(text),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 13),
                    child: Row(mainAxisSize: MainAxisSize.min, children: [
                      if (emoji != null) ...[Text(emoji, style: const TextStyle(fontSize: 13)), const SizedBox(width: 6)],
                      Text(text,
                          style: const TextStyle(
                              color: BrokaColors.textHigh, fontSize: 12.5, fontWeight: FontWeight.w600)),
                    ]),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _composer() {
    final canSend = _hasDraft && !_s.thinking;
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 12),
      child: Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
        Expanded(
          child: AnimatedContainer(
            duration: BrokaMotion.of(context, BrokaMotion.instant),
            padding: const EdgeInsets.symmetric(horizontal: 16),
            decoration: BoxDecoration(
              color: BrokaColors.bgCard.withOpacity(0.94),
              borderRadius: BorderRadius.circular(24),
              border: Border.all(
                color: _focused ? BrokaColors.neonBlue.withOpacity(0.6) : BrokaColors.border,
                width: _focused ? 1.3 : 1,
              ),
            ),
            child: TextField(
              key: const Key('zeno-text-field'),
              controller: _text,
              focusNode: _focus,
              minLines: 1,
              maxLines: 4,
              textCapitalization: TextCapitalization.sentences,
              textInputAction: TextInputAction.send,
              onSubmitted: (_) => _submit(),
              style: const TextStyle(color: BrokaColors.textHigh, fontSize: 15.5, height: 1.35),
              cursorColor: BrokaColors.neonBlue,
              decoration: const InputDecoration(
                isDense: true,
                filled: false,
                hintText: 'Ask Zeno anything…',
                hintStyle: TextStyle(color: BrokaColors.textMid, fontSize: 15),
                border: InputBorder.none,
                enabledBorder: InputBorder.none,
                focusedBorder: InputBorder.none,
                contentPadding: EdgeInsets.symmetric(vertical: 13),
              ),
            ),
          ),
        ),
        const SizedBox(width: 8),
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
                opacity: canSend || _s.thinking ? 1 : 0.45,
                child: Container(
                  width: 46,
                  height: 46,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    gradient: const LinearGradient(
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                      colors: [BrokaColors.neonPurple, BrokaColors.neonBlue],
                    ),
                    boxShadow: [BoxShadow(color: BrokaColors.neonBlue.withOpacity(0.3), blurRadius: 12)],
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
      ]),
    );
  }
}

/// Zeno's face with its online dot, its name, and the panel's two buttons.
class _Header extends StatelessWidget {
  const _Header({required this.tight, required this.onMinimize, required this.onClose});

  final bool tight;
  final VoidCallback onMinimize;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) => Padding(
        padding: EdgeInsets.fromLTRB(14, tight ? 6 : 12, 6, tight ? 4 : 10),
        child: Row(children: [
          SizedBox.square(
            dimension: tight ? 30 : 36,
            child: Stack(clipBehavior: Clip.none, children: [
              ZenoAvatar(size: tight ? 30 : 36, glow: true),
              Positioned(
                right: -1,
                bottom: -1,
                child: Container(
                  width: 11,
                  height: 11,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: BrokaColors.neonGreen,
                    border: Border.all(color: const Color(0xFF111833), width: 2),
                    boxShadow: [BoxShadow(color: BrokaColors.neonGreen.withOpacity(0.6), blurRadius: 6)],
                  ),
                ),
              ),
            ]),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
              const Text('Zeno',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: BrokaColors.textHigh, fontSize: 16.5, fontWeight: FontWeight.w800)),
              if (!tight)
                const Text.rich(
                  TextSpan(children: [
                    TextSpan(
                        text: 'Online',
                        style: TextStyle(color: BrokaColors.neonGreen, fontWeight: FontWeight.w600)),
                    TextSpan(text: '  ·  Text Mode', style: TextStyle(color: BrokaColors.textMid)),
                  ]),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 11.5),
                ),
            ]),
          ),
          IconButton(
            key: const Key('zeno-text-minimize'),
            tooltip: 'Minimize chat',
            onPressed: onMinimize,
            icon: const Icon(Icons.keyboard_arrow_down_rounded, color: BrokaColors.textHigh, size: 26),
          ),
          IconButton(
            key: const Key('zeno-text-close'),
            tooltip: 'Close chat',
            onPressed: onClose,
            icon: const Icon(Icons.close_rounded, color: BrokaColors.textMid, size: 22),
          ),
        ]),
      );
}

/// One message: Zeno's on a dark card beside its face, the user's on the
/// chat's gradient - the Zeno tab's two kinds.
class _Bubble extends StatelessWidget {
  const _Bubble({super.key, required this.fromZeno, required this.text, this.stream = false, this.onWritten});

  final bool fromZeno;
  final String text;
  final bool stream;
  final VoidCallback? onWritten;

  @override
  Widget build(BuildContext context) {
    final width = MediaQuery.sizeOf(context).width;
    final maxWidth = math.min(width, ZenoTextChat.maxWidth) * 0.74;
    final body = Container(
      padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 10),
      constraints: BoxConstraints(maxWidth: maxWidth),
      decoration: fromZeno ? zenoBubbleDecoration() : myBubbleDecoration(),
      child: fromZeno
          ? ZenoStreamingText(
              text,
              style: const TextStyle(color: BrokaColors.textHigh, fontSize: 14.5, height: 1.45),
              animate: stream,
              onDone: onWritten,
            )
          : Text(text, style: const TextStyle(color: Colors.white, fontSize: 14.5, height: 1.45)),
    );
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisAlignment: fromZeno ? MainAxisAlignment.start : MainAxisAlignment.end,
        children: [
          if (fromZeno) ...[const ZenoAvatar(size: 24), const SizedBox(width: 8)],
          Flexible(child: body),
        ],
      ),
    );
  }
}

class _RetryButton extends StatelessWidget {
  const _RetryButton({super.key, required this.onTap});

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(left: 32, bottom: 12),
        child: Align(
          alignment: Alignment.centerLeft,
          child: OutlinedButton.icon(
            key: const Key('zeno-text-retry'),
            onPressed: onTap,
            icon: const Icon(Icons.refresh_rounded, size: 16),
            label: const Text('Try again'),
            style: OutlinedButton.styleFrom(
              foregroundColor: BrokaColors.textHigh,
              side: BorderSide(color: BrokaColors.neonBlue.withOpacity(0.5)),
              shape: const StadiumBorder(),
              visualDensity: VisualDensity.compact,
            ),
          ),
        ),
      );
}

extension<T> on List<T> {
  T? lastWhereOrNull(bool Function(T) test) {
    for (var i = length - 1; i >= 0; i--) {
      if (test(this[i])) return this[i];
    }
    return null;
  }
}
