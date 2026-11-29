// BROKA - the sheets the chat opens over itself.
//
// The photo and document previews, the sheet a long-press on a message
// opens, and the strip that shows what is being replied to each drew their
// own plain card: a small "Preview" over a photo floating in an empty panel,
// a caption box whose hint was the dimmest text colour on the card colour
// (1.6:1, so it read as an empty box) with "0/1000" under it, "Send" as a
// text link in the far corner, and a reply sheet that was one dim line of the
// message above a bare "Reply" row.
//
// These are the pieces they are built from now: one sheet surface, one
// header that says who it is going to, one caption bar with the send button
// beside it - where the thumb already is, right above the keyboard - and one
// way to show the message being quoted.
//
// Presentation only. What is sent, and when, stays in negotiation_screen.dart.
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../main.dart' show BrokaColors;
import 'chat_parts.dart' show kChatCalmGradient;

/// Opens one of the chat's sheets. The route's own background is transparent
/// so [ChatSheetSurface] is the whole surface; [tall] lets it grow past the
/// default 9/16 of the screen (the previews have a photo and a keyboard to
/// fit).
Future<T?> showChatSheet<T>(
  BuildContext context, {
  required WidgetBuilder builder,
  bool tall = false,
}) =>
    showModalBottomSheet<T>(
      context: context,
      isScrollControlled: tall,
      useSafeArea: tall,
      backgroundColor: Colors.transparent,
      // A transparent Material with elevation still casts a grey shadow
      // over what is under it.
      elevation: 0,
      barrierColor: Colors.black.withOpacity(0.62),
      builder: (sheet) => ChatSheetSurface(child: builder(sheet)),
    );

/// What every chat sheet is drawn on: the app's night navy with a violet
/// wash at the top, so a sheet reads as part of BROKA rather than a grey
/// system panel.
class ChatSheetSurface extends StatelessWidget {
  const ChatSheetSurface({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) => DecoratedBox(
        decoration: BoxDecoration(
          gradient: const LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [Color(0xFF15183B), BrokaColors.bgMid],
            stops: [0.0, 0.5],
          ),
          borderRadius: const BorderRadius.vertical(top: Radius.circular(28)),
          border: Border.all(color: Colors.white.withOpacity(0.08)),
        ),
        child: child,
      );
}

/// The grab handle at the top of a sheet.
class ChatSheetHandle extends StatelessWidget {
  const ChatSheetHandle({super.key});

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(top: 10, bottom: 4),
        child: Center(
          child: Container(
            width: 38,
            height: 4,
            decoration: BoxDecoration(
              color: Colors.white.withOpacity(0.22),
              borderRadius: BorderRadius.circular(2),
            ),
          ),
        ),
      );
}

/// A round 40dp button: the close on a sheet's header.
class ChatRoundButton extends StatelessWidget {
  const ChatRoundButton({
    super.key,
    required this.icon,
    required this.tooltip,
    required this.onTap,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Tooltip(
        message: tooltip,
        child: Material(
          color: BrokaColors.bgCard.withOpacity(0.9),
          shape: CircleBorder(side: BorderSide(color: Colors.white.withOpacity(0.10))),
          child: InkWell(
            customBorder: const CircleBorder(),
            onTap: onTap,
            child: SizedBox(
              width: 40,
              height: 40,
              child: Icon(icon, size: 20, color: BrokaColors.textHigh),
            ),
          ),
        ),
      );
}

/// The title row of a preview sheet: close on the left, what this is and
/// who it is going to in the middle. There is no Send up here - it sits
/// beside the caption (ChatCaptionBar), under the thumb.
class ChatSheetHeader extends StatelessWidget {
  const ChatSheetHeader({
    super.key,
    required this.title,
    this.subtitle,
    required this.onClose,
  });

  final String title;
  final String? subtitle;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(14, 6, 14, 0),
        child: Row(children: [
          ChatRoundButton(
            icon: Icons.close_rounded,
            tooltip: 'Close without sending',
            onTap: onClose,
          ),
          Expanded(
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              Text(title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                      color: BrokaColors.textHigh,
                      fontSize: 17,
                      fontWeight: FontWeight.w800)),
              if (subtitle != null)
                Text(subtitle!,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.center,
                    style: const TextStyle(color: BrokaColors.textMid, fontSize: 12.5)),
            ]),
          ),
          // As wide as the close button, so the title is centred on the sheet.
          const SizedBox(width: 40),
        ]),
      );
}

/// The round send button, in the same gradient and arrow as the composer's
/// own. [count] above one puts the number of things it sends on it.
class ChatSendCircle extends StatelessWidget {
  const ChatSendCircle({
    super.key,
    required this.onTap,
    this.count = 1,
    this.label = 'Send',
    this.size = 52,
  });

  final VoidCallback onTap;
  final int count;

  /// What a screen reader says.
  final String label;
  final double size;

  @override
  Widget build(BuildContext context) => Semantics(
        button: true,
        label: label,
        // The label already says how many; the badge's own "3" would be read
        // out a second time, as "Send 3 photos, 3".
        excludeSemantics: true,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          child: SizedBox(
            width: size,
            height: size,
            child: Stack(clipBehavior: Clip.none, children: [
              Container(
                width: size,
                height: size,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  gradient: const LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    colors: kChatCalmGradient,
                  ),
                  boxShadow: [
                    BoxShadow(
                        color: BrokaColors.neonBlue.withOpacity(0.35),
                        blurRadius: 14,
                        offset: const Offset(0, 4)),
                  ],
                ),
                child: const Icon(Icons.arrow_upward_rounded, color: Colors.white, size: 26),
              ),
              if (count > 1)
                Positioned(
                  top: -5,
                  right: -5,
                  child: Container(
                    constraints: const BoxConstraints(minWidth: 22, minHeight: 22),
                    padding: const EdgeInsets.symmetric(horizontal: 5),
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: Colors.white,
                      borderRadius: BorderRadius.circular(11),
                      border: Border.all(color: BrokaColors.bgMid, width: 2),
                    ),
                    // Fixed against the text size: it is a badge on a 52dp
                    // button, not a line of text.
                    child: Text('$count',
                        textScaler: TextScaler.noScaling,
                        style: const TextStyle(
                            color: Color(0xFF2F2A66),
                            fontSize: 11.5,
                            fontWeight: FontWeight.w900)),
                  ),
                ),
            ]),
          ),
        ),
      );
}

/// The caption field with the send button beside it.
///
/// The hint is [BrokaColors.textMid]: the app-wide hint colour is
/// [BrokaColors.textLow], which on the card colour is close to invisible
/// (1.6:1) and made the field read as an empty box. The "n/1000" counter
/// only appears once the limit is near - "0/1000" under an empty field is
/// noise.
class ChatCaptionBar extends StatelessWidget {
  const ChatCaptionBar({
    super.key,
    required this.controller,
    required this.hint,
    required this.onSend,
    this.sendKey,
    this.count = 1,
    this.sendLabel = 'Send',
    this.maxLength = 1000,
  });

  final TextEditingController controller;
  final String hint;
  final VoidCallback onSend;

  /// Lets a test (and the chat) reach the send button by key.
  final Key? sendKey;

  /// How many things Send sends: shown on the button above one.
  final int count;
  final String sendLabel;
  final int maxLength;

  static OutlineInputBorder _edge(Color color, [double width = 1]) => OutlineInputBorder(
        borderRadius: BorderRadius.circular(26),
        borderSide: BorderSide(color: color, width: width),
      );

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 14),
        child: Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
          Expanded(
            child: TextField(
              controller: controller,
              style: const TextStyle(color: BrokaColors.textHigh, fontSize: 15.5, height: 1.3),
              cursorColor: BrokaColors.neonBlue,
              minLines: 1,
              maxLines: 4,
              maxLength: maxLength,
              textCapitalization: TextCapitalization.sentences,
              buildCounter: (context, {required currentLength, required isFocused, required maxLength}) {
                if (maxLength == null || currentLength < maxLength * 0.9) return null;
                return Text('$currentLength/$maxLength',
                    style: TextStyle(
                        color: currentLength >= maxLength
                            ? BrokaColors.danger
                            : BrokaColors.textMid,
                        fontSize: 11.5));
              },
              decoration: InputDecoration(
                isDense: true,
                filled: true,
                fillColor: BrokaColors.bgCard,
                hintText: hint,
                // One line, even when typed over: a hint that wraps still
                // counts toward the field's height after it is hidden, and
                // the long one ("...to the first photo") made the field a
                // line taller than a single photo's.
                hintMaxLines: 1,
                hintStyle: const TextStyle(
                    color: BrokaColors.textMid,
                    fontSize: 15,
                    overflow: TextOverflow.ellipsis),
                contentPadding: const EdgeInsets.symmetric(horizontal: 18, vertical: 15),
                border: _edge(BrokaColors.border),
                enabledBorder: _edge(BrokaColors.border),
                focusedBorder: _edge(BrokaColors.neonBlue.withOpacity(0.6), 1.4),
              ),
            ),
          ),
          const SizedBox(width: 10),
          ChatSendCircle(key: sendKey, onTap: onSend, count: count, label: sendLabel),
        ]),
      );
}

// ── Photos ────────────────────────────────────────────────────────────────

/// The preview before photos are sent: the photo big, all of them in a strip
/// under it - tap one to look at it, its × takes it out, + adds more - and a
/// caption, which goes with the first. Closing sends nothing: the bytes stay
/// on the phone unsent.
///
/// [photos] is changed in place, as the documents' preview does, so the chat
/// reads what is left of it once the sheet pops. It pops `true` for Send and
/// `false` for close (or for taking out the only photo).
class ChatPhotosPreviewSheet extends StatefulWidget {
  const ChatPhotosPreviewSheet({
    super.key,
    required this.photos,
    required this.captionController,
    required this.recipient,
    required this.maxPhotos,
    required this.pickMore,
  });

  final List<File> photos;
  final TextEditingController captionController;

  /// Who they go to, by name: "To Arnold".
  final String recipient;
  final int maxPhotos;

  /// Asks the gallery for up to `room` more photos.
  final Future<List<File>> Function(BuildContext context, int room) pickMore;

  @override
  State<ChatPhotosPreviewSheet> createState() => _ChatPhotosPreviewSheetState();
}

class _ChatPhotosPreviewSheetState extends State<ChatPhotosPreviewSheet> {
  int _current = 0;

  /// Everything in the sheet but the photo: the handle, the header, the
  /// strip, the caption bar and the gaps between them.
  static const _chromeHeight = 250.0;

  Future<void> _addMore() async {
    final room = widget.maxPhotos - widget.photos.length;
    if (room <= 0) return;
    final more = await widget.pickMore(context, room);
    if (more.isEmpty || !mounted) return;
    setState(() {
      widget.photos.addAll(more.take(room));
      _current = widget.photos.length - 1;
    });
  }

  void _removeAt(int i) {
    if (widget.photos.length == 1) {
      Navigator.pop(context, false);
      return;
    }
    setState(() {
      widget.photos.removeAt(i);
      if (_current >= widget.photos.length) _current = widget.photos.length - 1;
    });
  }

  @override
  Widget build(BuildContext context) {
    final photos = widget.photos;
    if (photos.isEmpty) return const SizedBox.shrink();
    final current = _current.clamp(0, photos.length - 1);
    final many = photos.length > 1;
    final media = MediaQuery.of(context);
    // With the keyboard up (typing the caption) the photo gives way to what
    // is left above the keyboard, so the caption and Send stay on screen
    // instead of scrolling off. A fixed share of the screen was not enough on
    // a short phone: at 640dp with a 280dp keyboard Send sat under it.
    final keyboard = media.viewInsets.bottom > 0;
    final room = media.size.height - media.viewInsets.bottom - media.padding.vertical;
    // The upper bound is never under the lower: in a window shorter than
    // 320dp (landscape, split screen) 30% of it is under 96, and clamp throws
    // when its bounds cross.
    final stageHeight = keyboard
        ? (room - _chromeHeight).clamp(96.0, math.max<double>(96.0, media.size.height * 0.30))
        : (media.size.height * 0.44).clamp(180.0, 440.0);
    return SafeArea(
      top: false,
      child: Padding(
        padding: EdgeInsets.only(bottom: media.viewInsets.bottom),
        // Scrolls on a short phone with the keyboard up, rather than
        // overflowing the sheet.
        child: SingleChildScrollView(
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            const ChatSheetHandle(),
            ChatSheetHeader(
              title: many ? '${photos.length} photos' : 'Preview',
              subtitle: 'To ${widget.recipient}',
              onClose: () => Navigator.pop(context, false),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
              child: _PhotoStage(
                file: photos[current],
                height: stageHeight,
                position: many ? current + 1 : null,
                total: photos.length,
              ),
            ),
            const SizedBox(height: 10),
            SizedBox(
              height: 72,
              child: ListView(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(horizontal: 16),
                children: [
                  for (var i = 0; i < photos.length; i++)
                    ChatPreviewThumb(
                      key: ValueKey('preview-thumb-$i'),
                      file: photos[i],
                      label: 'Photo ${i + 1} of ${photos.length}',
                      selected: i == current,
                      removable: many,
                      onTap: () => setState(() => _current = i),
                      onRemove: () => _removeAt(i),
                    ),
                  if (photos.length < widget.maxPhotos) _AddMoreTile(onTap: _addMore),
                ],
              ),
            ),
            ChatCaptionBar(
              controller: widget.captionController,
              hint: many ? 'Add a caption to the first photo (optional)' : 'Add a caption (optional)',
              sendKey: const Key('photos-send'),
              count: photos.length,
              sendLabel: many ? 'Send ${photos.length} photos' : 'Send photo',
              onSend: () => Navigator.pop(context, true),
            ),
          ]),
        ),
      ),
    );
  }
}

/// The photo being looked at. It sits on a blurred, darkened copy of itself,
/// so a tall screenshot or a wide landscape fills the stage with its own
/// colours rather than floating in an empty dark panel.
class _PhotoStage extends StatelessWidget {
  const _PhotoStage({
    required this.file,
    required this.height,
    required this.position,
    required this.total,
  });

  final File file;
  final double height;

  /// 1-based place among several; null for a single photo.
  final int? position;
  final int total;

  @override
  Widget build(BuildContext context) => ClipRRect(
        borderRadius: BorderRadius.circular(22),
        child: Container(
          width: double.infinity,
          height: height,
          decoration: BoxDecoration(
            color: BrokaColors.bgCard,
            borderRadius: BorderRadius.circular(22),
            border: Border.all(color: Colors.white.withOpacity(0.08)),
          ),
          child: Stack(fit: StackFit.expand, children: [
            AnimatedSwitcher(
              duration: const Duration(milliseconds: 200),
              child: Stack(
                key: ValueKey(file.path),
                fit: StackFit.expand,
                children: [
                  ImageFiltered(
                    imageFilter: ui.ImageFilter.blur(sigmaX: 28, sigmaY: 28),
                    // Decoded tiny: it is blurred past recognition anyway.
                    child: Image.file(file,
                        fit: BoxFit.cover,
                        cacheWidth: 96,
                        errorBuilder: (_, __, ___) => const SizedBox.shrink()),
                  ),
                  ColoredBox(color: Colors.black.withOpacity(0.42)),
                  Padding(
                    padding: const EdgeInsets.all(6),
                    child: Image.file(file,
                        fit: BoxFit.contain,
                        errorBuilder: (_, __, ___) => const Center(
                            child: Icon(Icons.broken_image_outlined,
                                color: BrokaColors.textMid, size: 44))),
                  ),
                ],
              ),
            ),
            if (position != null)
              Positioned(
                top: 10,
                left: 10,
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                  decoration: BoxDecoration(
                    color: Colors.black.withOpacity(0.55),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Text('$position / $total',
                      textScaler: TextScaler.noScaling,
                      style: const TextStyle(
                          color: Colors.white, fontSize: 12, fontWeight: FontWeight.w700)),
                ),
              ),
          ]),
        ),
      );
}

/// A photo in the strip under the stage: tap to look at it, × to take it out
/// (only with more than one - the close button at the top is the way out of
/// a single photo).
class ChatPreviewThumb extends StatelessWidget {
  const ChatPreviewThumb({
    super.key,
    required this.file,
    this.label = 'Photo',
    required this.selected,
    required this.removable,
    required this.onTap,
    required this.onRemove,
  });

  final File file;

  /// What a screen reader says: "Photo 2 of 3".
  final String label;
  final bool selected;
  final bool removable;
  final VoidCallback onTap;
  final VoidCallback onRemove;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(right: 8),
        child: SizedBox(
          width: 64,
          height: 70,
          child: Stack(children: [
            Positioned(
              left: 0,
              bottom: 0,
              child: Semantics(
                button: true,
                selected: selected,
                label: label,
                excludeSemantics: true,
                child: GestureDetector(
                  onTap: onTap,
                  child: AnimatedContainer(
                    duration: const Duration(milliseconds: 160),
                    width: 58,
                    height: 58,
                    clipBehavior: Clip.antiAlias,
                    decoration: BoxDecoration(
                      color: BrokaColors.bgCard,
                      borderRadius: BorderRadius.circular(14),
                      border: Border.all(
                        color: selected ? BrokaColors.neonBlue : Colors.white.withOpacity(0.12),
                        width: selected ? 2.2 : 1,
                      ),
                      boxShadow: selected
                          ? [
                              BoxShadow(
                                  color: BrokaColors.neonBlue.withOpacity(0.35),
                                  blurRadius: 10),
                            ]
                          : null,
                    ),
                    // Decoded small: ten full-size photos in a strip held tens
                    // of megabytes for 58dp squares.
                    child: Opacity(
                      opacity: selected ? 1 : 0.72,
                      child: Image.file(file,
                          fit: BoxFit.cover,
                          cacheWidth: 180,
                          errorBuilder: (_, __, ___) => const Icon(Icons.broken_image_outlined,
                              color: BrokaColors.textMid, size: 22)),
                    ),
                  ),
                ),
              ),
            ),
            if (removable)
              Positioned(
                right: 0,
                top: 0,
                child: Semantics(
                  button: true,
                  label: 'Take this photo out',
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: onRemove,
                    // A generous target around a small badge.
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(6, 0, 0, 6),
                      child: Container(
                        width: 22,
                        height: 22,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: const Color(0xFF0B0F1E),
                          border: Border.all(color: Colors.white.withOpacity(0.55)),
                        ),
                        child: const Icon(Icons.close_rounded, color: Colors.white, size: 14),
                      ),
                    ),
                  ),
                ),
              ),
          ]),
        ),
      );
}

class _AddMoreTile extends StatelessWidget {
  const _AddMoreTile({required this.onTap});

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Align(
        alignment: Alignment.bottomCenter,
        child: Tooltip(
          message: 'Add more photos',
          child: InkWell(
            borderRadius: BorderRadius.circular(14),
            onTap: onTap,
            child: Container(
              width: 58,
              height: 58,
              decoration: BoxDecoration(
                color: BrokaColors.neonBlue.withOpacity(0.10),
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: BrokaColors.neonBlue.withOpacity(0.55)),
              ),
              child: const Icon(Icons.add_photo_alternate_outlined,
                  color: BrokaColors.neonBlue, size: 26),
            ),
          ),
        ),
      );
}

// ── Messages ──────────────────────────────────────────────────────────────

/// One thing the message sheet offers.
class ChatMessageAction {
  const ChatMessageAction({
    required this.id,
    required this.icon,
    required this.title,
    this.subtitle,
    this.color = BrokaColors.neonBlue,
    this.destructive = false,
    this.tileKey,
  });

  /// What the sheet pops with.
  final String id;
  final IconData icon;
  final String title;
  final String? subtitle;
  final Color color;

  /// Set apart from the rest, under them, in red.
  final bool destructive;
  final Key? tileKey;
}

/// The sheet a long-press on a message opens: the message itself on top as
/// the card a reply will quote - who said it and what - and what can be done
/// with it under that, each action with its own colour. Pops the chosen
/// action's id, or null.
Future<String?> showChatMessageActions(
  BuildContext context, {
  required String sender,
  required bool mine,
  required String preview,
  IconData? kindIcon,
  required List<ChatMessageAction> actions,
}) =>
    showChatSheet<String>(
      context,
      builder: (sheet) => SafeArea(
        top: false,
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          const ChatSheetHandle(),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
            child: ChatQuoteCard(sender: sender, mine: mine, text: preview, kindIcon: kindIcon),
          ),
          const SizedBox(height: 12),
          Flexible(
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                _ActionGroup(
                  actions: [for (final a in actions) if (!a.destructive) a],
                  onPick: (id) => Navigator.pop(sheet, id),
                ),
                if (actions.any((a) => a.destructive)) ...[
                  const SizedBox(height: 10),
                  _ActionGroup(
                    actions: [for (final a in actions) if (a.destructive) a],
                    onPick: (id) => Navigator.pop(sheet, id),
                  ),
                ],
              ]),
            ),
          ),
        ]),
      ),
    );

/// A message, quoted: its sender, a kind icon for photos, voice notes and
/// documents, and up to three lines of what it said. Used on the message
/// sheet; the reply strip and the bubbles' quote carry the same accent bar.
class ChatQuoteCard extends StatelessWidget {
  const ChatQuoteCard({
    super.key,
    required this.sender,
    required this.mine,
    required this.text,
    this.kindIcon,
  });

  final String sender;

  /// Mine is violet, theirs blue - the colours of the bubbles.
  final bool mine;
  final String text;
  final IconData? kindIcon;

  @override
  Widget build(BuildContext context) {
    final accent = mine ? BrokaColors.neonPurple : BrokaColors.neonBlue;
    return ClipRRect(
      borderRadius: BorderRadius.circular(18),
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: BrokaColors.bgCard,
          border: Border(left: BorderSide(color: accent, width: 4)),
        ),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
          child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            if (kindIcon != null) ...[
              Container(
                width: 38,
                height: 38,
                decoration: BoxDecoration(
                  color: accent.withOpacity(0.16),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Icon(kindIcon, size: 20, color: accent),
              ),
              const SizedBox(width: 12),
            ],
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(sender,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                        color: accent, fontSize: 12.5, fontWeight: FontWeight.w800)),
                const SizedBox(height: 3),
                Text(text,
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                        color: BrokaColors.textHigh, fontSize: 14.5, height: 1.35)),
              ]),
            ),
          ]),
        ),
      ),
    );
  }
}

class _ActionGroup extends StatelessWidget {
  const _ActionGroup({required this.actions, required this.onPick});

  final List<ChatMessageAction> actions;
  final ValueChanged<String> onPick;

  @override
  Widget build(BuildContext context) {
    if (actions.isEmpty) return const SizedBox.shrink();
    final danger = actions.every((a) => a.destructive);
    return Container(
      decoration: BoxDecoration(
        color: danger ? BrokaColors.danger.withOpacity(0.07) : BrokaColors.bgCard.withOpacity(0.85),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(
            color: danger ? BrokaColors.danger.withOpacity(0.28) : Colors.white.withOpacity(0.07)),
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(18),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          for (var i = 0; i < actions.length; i++) ...[
            if (i > 0)
              Divider(height: 1, indent: 66, color: Colors.white.withOpacity(0.06)),
            _ActionTile(action: actions[i], onTap: () => onPick(actions[i].id)),
          ],
        ]),
      ),
    );
  }
}

class _ActionTile extends StatelessWidget {
  const _ActionTile({required this.action, required this.onTap});

  final ChatMessageAction action;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Material(
        color: Colors.transparent,
        child: InkWell(
          key: action.tileKey,
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
            child: Row(children: [
              Container(
                width: 40,
                height: 40,
                decoration: BoxDecoration(
                  color: action.color.withOpacity(0.15),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Icon(action.icon, size: 21, color: action.color),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(action.title,
                      style: TextStyle(
                          color: action.destructive ? BrokaColors.danger : BrokaColors.textHigh,
                          fontSize: 15.5,
                          fontWeight: FontWeight.w700)),
                  if (action.subtitle != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: Text(action.subtitle!,
                          style: const TextStyle(color: BrokaColors.textMid, fontSize: 12.5)),
                    ),
                ]),
              ),
            ]),
          ),
        ),
      );
}

// ── Replying ──────────────────────────────────────────────────────────────

/// The reply being composed, pinned above the composer with a clear ×: a
/// reply glyph, who it answers, and what they said. Kept to two lines on
/// purpose - it must not make the composer tall.
///
/// [replyingTo] is a name; null when answering oneself.
class ChatReplyStrip extends StatelessWidget {
  const ChatReplyStrip({
    super.key,
    required this.replyingTo,
    required this.preview,
    this.kindIcon,
    required this.onCancel,
  });

  final String? replyingTo;
  final String preview;
  final IconData? kindIcon;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(12, 6, 12, 0),
        child: Container(
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(18),
            border: Border.all(color: BrokaColors.neonBlue.withOpacity(0.30)),
            boxShadow: [
              BoxShadow(
                  color: Colors.black.withOpacity(0.28),
                  blurRadius: 12,
                  offset: const Offset(0, 3)),
            ],
          ),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(17),
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: BrokaColors.bgCard.withOpacity(0.97),
                border: const Border(left: BorderSide(color: BrokaColors.neonBlue, width: 4)),
              ),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(10, 8, 4, 8),
                child: Row(children: [
                  Container(
                    width: 34,
                    height: 34,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: BrokaColors.neonBlue.withOpacity(0.15),
                    ),
                    child: const Icon(Icons.reply_rounded, size: 19, color: BrokaColors.neonBlue),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(replyingTo == null ? 'Replying to yourself' : 'Replying to $replyingTo',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                                color: BrokaColors.neonBlue,
                                fontSize: 12.5,
                                fontWeight: FontWeight.w800)),
                        const SizedBox(height: 2),
                        Row(children: [
                          if (kindIcon != null) ...[
                            Icon(kindIcon, size: 15, color: BrokaColors.textMid),
                            const SizedBox(width: 5),
                          ],
                          Expanded(
                            child: Text(preview,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                    color: BrokaColors.textHigh, fontSize: 13.5)),
                          ),
                        ]),
                      ],
                    ),
                  ),
                  IconButton(
                    tooltip: 'Cancel reply',
                    visualDensity: VisualDensity.compact,
                    onPressed: onCancel,
                    icon: const Icon(Icons.close_rounded, color: BrokaColors.textMid, size: 20),
                  ),
                ]),
              ),
            ),
          ),
        ),
      );
}
