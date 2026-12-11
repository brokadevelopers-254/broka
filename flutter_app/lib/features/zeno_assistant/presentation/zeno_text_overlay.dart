import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../../main.dart' show BrokaColors;
import '../../../services/zeno_chat_store.dart';
import '../../../theme/motion.dart';
import '../../../widgets/zeno_avatar.dart';
import '../../buy_agent/presentation/widgets/agent_hud.dart' show AgentWaves;
import '../zeno_session.dart';

/// Floating Text Mode panel mounted above the Navigator by [ZenoSessionHost].
/// Keeps the underlying screen mounted and intact while letting the user
/// converse with Zeno via [ZenoSession.send].
class ZenoTextOverlay extends StatefulWidget {
  const ZenoTextOverlay({
    super.key,
    required this.session,
    this.actionCard,
  });

  final ZenoSession session;
  final Widget? actionCard;

  @override
  State<ZenoTextOverlay> createState() => _ZenoTextOverlayState();
}

class _ZenoTextOverlayState extends State<ZenoTextOverlay> {
  final _text = TextEditingController();
  final _focus = FocusNode();
  final _scroll = ScrollController();
  int _lastTurnCount = 0;

  ZenoSession get _s => widget.session;

  @override
  void initState() {
    super.initState();
    _lastTurnCount = _s.textTurns.length;
    _s.addListener(_onSession);
    WidgetsBinding.instance.addPostFrameCallback((_) => _scrollToBottom(jump: true));
  }

  @override
  void didUpdateWidget(ZenoTextOverlay old) {
    super.didUpdateWidget(old);
    if (old.session != widget.session) {
      old.session.removeListener(_onSession);
      widget.session.addListener(_onSession);
    }
  }

  void _onSession() {
    final count = _s.textTurns.length;
    if (count != _lastTurnCount || _s.thinking) {
      _lastTurnCount = count;
      WidgetsBinding.instance.addPostFrameCallback((_) => _scrollToBottom());
    }
  }

  void _scrollToBottom({bool jump = false}) {
    if (!mounted || !_scroll.hasClients) return;
    final max = _scroll.position.maxScrollExtent;
    if (jump) {
      _scroll.jumpTo(max);
    } else {
      _scroll.animateTo(
        max,
        duration: BrokaMotion.of(context, BrokaMotion.quick),
        curve: BrokaMotion.enter,
      );
    }
  }

  @override
  void dispose() {
    _s.removeListener(_onSession);
    _text.dispose();
    _focus.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _submit([String? preset]) {
    final msg = (preset ?? _text.text).trim();
    if (msg.isEmpty) return;
    if (preset == null) _text.clear();
    _s.send(msg);
  }

  @override
  Widget build(BuildContext context) {
    final mq = MediaQuery.of(context);
    final keyboard = mq.viewInsets.bottom;
    final safeTop = mq.padding.top;
    final safeBottom = keyboard > 0 ? keyboard : mq.padding.bottom;
    final availableHeight = math.max(260.0, mq.size.height - safeTop - safeBottom - 24);
    final panelHeight = (availableHeight * 0.72).clamp(280.0, math.min(680.0, availableHeight));
    final turns = _s.textTurns;
    final suggestions = _s.suggestions;

    return Material(
      key: const Key('zeno-text-overlay'),
      color: Colors.black.withOpacity(0.45),
      child: Stack(
        children: [
          Positioned.fill(
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: _s.minimizeTextOverlay,
              child: const SizedBox.expand(),
            ),
          ),
          AnimatedPadding(
            duration: BrokaMotion.of(context, BrokaMotion.quick),
            curve: BrokaMotion.enter,
            padding: EdgeInsets.fromLTRB(
              12,
              safeTop + 12,
              12,
              safeBottom + 12,
            ),
            child: Align(
              alignment: Alignment.bottomCenter,
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  maxWidth: 460,
                  maxHeight: panelHeight,
                ),
                child: Container(
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(24),
                    gradient: const LinearGradient(
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                      colors: [Color(0xFA0F172A), Color(0xFA070B16)],
                    ),
                    border: Border.all(
                      color: BrokaColors.neonPurple.withOpacity(0.42),
                      width: 1.2,
                    ),
                    boxShadow: [
                      BoxShadow(
                        color: BrokaColors.neonPurple.withOpacity(0.20),
                        blurRadius: 28,
                        spreadRadius: 1,
                      ),
                      BoxShadow(
                        color: BrokaColors.neonBlue.withOpacity(0.14),
                        blurRadius: 16,
                      ),
                    ],
                  ),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(23),
                    child: Column(
                      children: [
                        _Header(
                          thinking: _s.thinking,
                          onMinimize: _s.minimizeTextOverlay,
                          onClose: _s.end,
                        ),
                        if (_s.voiceExhausted)
                          _VoiceLimitNotice(
                            message: _s.voiceExhaustedMessage ??
                                'Voice turns renew at midnight. You can continue chatting in Text Mode.',
                          ),
                        Expanded(
                          child: turns.isEmpty && !_s.thinking
                              ? _EmptyState(onPick: _submit)
                              : ListView.builder(
                                  controller: _scroll,
                                  padding: const EdgeInsets.fromLTRB(14, 12, 14, 10),
                                  itemCount: turns.length + (_s.thinking ? 1 : 0),
                                  itemBuilder: (context, index) {
                                    if (index == turns.length) {
                                      return const _ThinkingBubble();
                                    }
                                    return _MessageBubble(turn: turns[index]);
                                  },
                                ),
                        ),
                        if (widget.actionCard != null)
                          Padding(
                            padding: const EdgeInsets.fromLTRB(12, 4, 12, 6),
                            child: widget.actionCard!,
                          ),
                        if (suggestions.isNotEmpty && !_s.thinking)
                          SizedBox(
                            height: 40,
                            child: ListView.separated(
                              scrollDirection: Axis.horizontal,
                              padding: const EdgeInsets.symmetric(horizontal: 14),
                              itemCount: suggestions.length,
                              separatorBuilder: (_, __) => const SizedBox(width: 8),
                              itemBuilder: (context, i) => ActionChip(
                                label: Text(
                                  suggestions[i],
                                  style: const TextStyle(
                                    color: BrokaColors.textHigh,
                                    fontSize: 12.5,
                                    fontWeight: FontWeight.w500,
                                  ),
                                ),
                                backgroundColor: BrokaColors.bgCard.withOpacity(0.9),
                                side: BorderSide(color: BrokaColors.neonBlue.withOpacity(0.38)),
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(18),
                                ),
                                onPressed: () => _submit(suggestions[i]),
                              ),
                            ),
                          ),
                        _Composer(
                          controller: _text,
                          focusNode: _focus,
                          thinking: _s.thinking,
                          onSubmit: () => _submit(),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _Header extends StatelessWidget {
  const _Header({
    required this.thinking,
    required this.onMinimize,
    required this.onClose,
  });

  final bool thinking;
  final VoidCallback onMinimize;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 10, 8, 10),
      decoration: BoxDecoration(
        color: BrokaColors.bgMid.withOpacity(0.85),
        border: Border(
          bottom: BorderSide(color: BrokaColors.border.withOpacity(0.7)),
        ),
      ),
      child: Row(
        children: [
          const ZenoAvatar(size: 32, glow: true),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                const Text(
                  'Zeno',
                  style: TextStyle(
                    color: BrokaColors.textHigh,
                    fontSize: 15.5,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 2),
                Row(
                  children: [
                    Container(
                      width: 6.5,
                      height: 6.5,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: thinking ? BrokaColors.neonCyan : BrokaColors.neonGreen,
                        boxShadow: [
                          BoxShadow(
                            color: (thinking ? BrokaColors.neonCyan : BrokaColors.neonGreen)
                                .withOpacity(0.7),
                            blurRadius: 5,
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 5),
                    Text(
                      thinking ? 'Thinking…' : 'Online',
                      style: const TextStyle(
                        color: BrokaColors.textMid,
                        fontSize: 11.5,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
          IconButton(
            key: const Key('zeno-text-minimize'),
            tooltip: 'Minimize Zeno',
            visualDensity: VisualDensity.compact,
            onPressed: onMinimize,
            icon: const Icon(Icons.keyboard_arrow_down_rounded, color: BrokaColors.textMid, size: 24),
          ),
          IconButton(
            key: const Key('zeno-text-close'),
            tooltip: 'Close Zeno',
            visualDensity: VisualDensity.compact,
            onPressed: onClose,
            icon: const Icon(Icons.close_rounded, color: BrokaColors.textMid, size: 20),
          ),
        ],
      ),
    );
  }
}

class _VoiceLimitNotice extends StatelessWidget {
  const _VoiceLimitNotice({required this.message});

  final String message;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
      decoration: BoxDecoration(
        color: BrokaColors.neonPurple.withOpacity(0.14),
        border: Border(
          bottom: BorderSide(color: BrokaColors.neonPurple.withOpacity(0.32)),
        ),
      ),
      child: Row(
        children: [
          const Icon(Icons.schedule_rounded, size: 16, color: BrokaColors.neonCyan),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              message,
              style: const TextStyle(color: BrokaColors.textHigh, fontSize: 12, height: 1.3),
            ),
          ),
        ],
      ),
    );
  }
}

class _EmptyState extends StatelessWidget {
  const _EmptyState({required this.onPick});

  final void Function(String) onPick;

  static const _starters = [
    'Search for a clean iPhone 13',
    'Open my inbox',
    'How does escrow work?',
  ];

  @override
  Widget build(BuildContext context) {
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const ZenoAvatar(size: 46, glow: true),
            const SizedBox(height: 12),
            const Text(
              'Ask Zeno anything',
              style: TextStyle(
                color: BrokaColors.textHigh,
                fontSize: 16,
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: 4),
            const Text(
              'Search listings, check prices, or navigate BROKA right from here.',
              textAlign: TextAlign.center,
              style: TextStyle(color: BrokaColors.textMid, fontSize: 13, height: 1.35),
            ),
            const SizedBox(height: 14),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              alignment: WrapAlignment.center,
              children: [
                for (final s in _starters)
                  ActionChip(
                    label: Text(
                      s,
                      style: const TextStyle(color: BrokaColors.textHigh, fontSize: 12.5),
                    ),
                    backgroundColor: BrokaColors.bgCard.withOpacity(0.85),
                    side: BorderSide(color: BrokaColors.neonPurple.withOpacity(0.4)),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
                    onPressed: () => onPick(s),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _MessageBubble extends StatelessWidget {
  const _MessageBubble({required this.turn});

  final ZenoStoredTurn turn;

  @override
  Widget build(BuildContext context) {
    final isUser = turn.role == 'user';
    return Align(
      alignment: isUser ? Alignment.centerRight : Alignment.centerLeft,
      child: Container(
        margin: const EdgeInsets.only(bottom: 10),
        constraints: BoxConstraints(
          maxWidth: MediaQuery.sizeOf(context).width * 0.72,
        ),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.only(
            topLeft: const Radius.circular(18),
            topRight: const Radius.circular(18),
            bottomLeft: Radius.circular(isUser ? 18 : 6),
            bottomRight: Radius.circular(isUser ? 6 : 18),
          ),
          gradient: isUser
              ? const LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: [BrokaColors.neonPurple, BrokaColors.neonBlue],
                )
              : null,
          color: isUser ? null : BrokaColors.bgCard.withOpacity(0.92),
          border: isUser
              ? null
              : Border.all(color: BrokaColors.neonBlue.withOpacity(0.28)),
        ),
        child: Text(
          turn.content,
          style: TextStyle(
            color: isUser ? Colors.white : BrokaColors.textHigh,
            fontSize: 14,
            height: 1.4,
          ),
        ),
      ),
    );
  }
}

class _ThinkingBubble extends StatelessWidget {
  const _ThinkingBubble();

  @override
  Widget build(BuildContext context) {
    return Align(
      alignment: Alignment.centerLeft,
      child: Container(
        margin: const EdgeInsets.only(bottom: 10),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        decoration: BoxDecoration(
          borderRadius: const BorderRadius.only(
            topLeft: Radius.circular(18),
            topRight: Radius.circular(18),
            bottomLeft: Radius.circular(6),
            bottomRight: Radius.circular(18),
          ),
          color: BrokaColors.bgCard.withOpacity(0.92),
          border: Border.all(color: BrokaColors.neonBlue.withOpacity(0.28)),
        ),
        child: const Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            AgentWaves(width: 34, height: 14),
            SizedBox(width: 8),
            Text(
              'Zeno is thinking…',
              style: TextStyle(color: BrokaColors.textMid, fontSize: 13),
            ),
          ],
        ),
      ),
    );
  }
}

class _Composer extends StatelessWidget {
  const _Composer({
    required this.controller,
    required this.focusNode,
    required this.thinking,
    required this.onSubmit,
  });

  final TextEditingController controller;
  final FocusNode focusNode;
  final bool thinking;
  final VoidCallback onSubmit;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
      decoration: BoxDecoration(
        color: BrokaColors.bgMid.withOpacity(0.9),
        border: Border(
          top: BorderSide(color: BrokaColors.border.withOpacity(0.7)),
        ),
      ),
      child: Row(
        children: [
          Expanded(
            child: TextField(
              key: const Key('zeno-text-field'),
              controller: controller,
              focusNode: focusNode,
              textInputAction: TextInputAction.send,
              onSubmitted: (_) => onSubmit(),
              minLines: 1,
              maxLines: 3,
              style: const TextStyle(color: BrokaColors.textHigh, fontSize: 14.5),
              cursorColor: BrokaColors.neonCyan,
              decoration: InputDecoration(
                hintText: 'Ask Zeno anything...',
                hintStyle: const TextStyle(color: BrokaColors.textMid, fontSize: 14),
                filled: true,
                fillColor: BrokaColors.bgCard.withOpacity(0.75),
                contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(22),
                  borderSide: BorderSide(color: BrokaColors.border.withOpacity(0.8)),
                ),
                enabledBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(22),
                  borderSide: BorderSide(color: BrokaColors.border.withOpacity(0.8)),
                ),
                focusedBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(22),
                  borderSide: const BorderSide(color: BrokaColors.neonPurple),
                ),
              ),
            ),
          ),
          const SizedBox(width: 8),
          Tooltip(
            message: 'Send',
            child: Material(
              color: Colors.transparent,
              child: InkWell(
                key: const Key('zeno-text-send'),
                onTap: thinking ? null : onSubmit,
                borderRadius: BorderRadius.circular(22),
                child: Opacity(
                  opacity: thinking ? 0.5 : 1.0,
                  child: Container(
                    width: 42,
                    height: 42,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      gradient: const LinearGradient(
                        begin: Alignment.topLeft,
                        end: Alignment.bottomRight,
                        colors: [BrokaColors.neonPurple, BrokaColors.neonBlue],
                      ),
                      boxShadow: [
                        BoxShadow(
                          color: BrokaColors.neonPurple.withOpacity(0.35),
                          blurRadius: 12,
                        ),
                      ],
                    ),
                    child: const Icon(Icons.arrow_upward_rounded, color: Colors.white, size: 20),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
