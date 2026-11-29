// The sheets the chat opens over itself (lib/widgets/chat_sheets.dart): the
// photo preview before sending, the sheet a long-press on a message opens,
// and the strip that shows what is being replied to.
//
// The flows through the real chat screen (several photos at once, the caption
// on the first, unsend, save, replying to a reply) are in
// chat_attachments_test.dart and chat_albums_and_saving_test.dart. This pins
// what those do not reach: how the pieces behave on their own and fit a small
// phone, which is where a sheet with a photo, a strip, a field and a keyboard
// goes wrong.
import 'dart:io';

import 'package:broka/widgets/chat_sheets.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show SemanticsFlag;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

Uint8List _png(int w, int h) {
  final image = img.Image(width: w, height: h);
  img.fill(image, color: img.ColorRgb8(30, 120, 200));
  return Uint8List.fromList(img.encodePng(image));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tmp;

  setUpAll(() async {
    // Real glyph widths for the overflow checks: the test font draws every
    // character a full em wide and reports overflows no phone would show.
    final fonts = '${Platform.environment['FLUTTER_ROOT'] ?? ''}/bin/cache/artifacts/material_fonts';
    if (Directory(fonts).existsSync()) {
      final roboto = FontLoader('Roboto');
      for (final f in ['Roboto-Regular.ttf', 'Roboto-Medium.ttf', 'Roboto-Bold.ttf']) {
        roboto.addFont(Future.value(ByteData.view(File('$fonts/$f').readAsBytesSync().buffer)));
      }
      await roboto.load();
    }
  });

  setUp(() => tmp = Directory.systemTemp.createTempSync('chat_sheets'));
  tearDown(() {
    try {
      tmp.deleteSync(recursive: true);
    } catch (_) {}
  });

  void phone(WidgetTester tester,
      {Size size = const Size(390, 844), double textScale = 1.0, double keyboard = 0}) {
    tester.view.physicalSize = Size(size.width * 2, size.height * 2);
    tester.view.devicePixelRatio = 2.0;
    tester.view.viewInsets = FakeViewPadding(bottom: keyboard * 2);
    tester.platformDispatcher.textScaleFactorTestValue = textScale;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
  }

  /// Real files: a photo's reads and decodes only move outside the test's
  /// fake clock. Real waits, then frames, until through.
  Future<void> settleIo(WidgetTester tester, {int rounds = 12}) async {
    for (var i = 0; i < rounds; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump(const Duration(milliseconds: 60));
    }
  }

  Future<List<File>> photos(WidgetTester tester, int n) async {
    final files = <File>[];
    await tester.runAsync(() async {
      for (var i = 0; i < n; i++) {
        final f = File('${tmp.path}/p$i.png');
        await f.writeAsBytes(_png(40 + i, 30));
        files.add(f);
      }
    });
    return files;
  }

  group('the photo preview', () {
    late List<File> list;
    late TextEditingController caption;
    bool? result;
    int? askedFor;
    List<File> more = const [];

    /// Opens the preview from a button, as the chat does, and keeps what it
    /// pops.
    Future<void> open(
      WidgetTester tester, {
      int count = 3,
      int max = 10,
      String recipient = 'Arnold',
    }) async {
      list = await photos(tester, count);
      caption = TextEditingController();
      result = null;
      askedFor = null;
      await tester.pumpWidget(MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: ElevatedButton(
                onPressed: () async {
                  result = await showChatSheet<bool>(
                    context,
                    tall: true,
                    builder: (_) => ChatPhotosPreviewSheet(
                      photos: list,
                      captionController: caption,
                      recipient: recipient,
                      maxPhotos: max,
                      pickMore: (_, room) async {
                        askedFor = room;
                        return more;
                      },
                    ),
                  );
                },
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ));
      await tester.tap(find.text('open'));
      await settleIo(tester);
    }

    testWidgets('says how many and to whom, and which one is open', (tester) async {
      phone(tester);
      await open(tester);

      expect(find.text('3 photos'), findsOneWidget);
      expect(find.text('To Arnold'), findsOneWidget);
      expect(find.text('1 / 3'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('preview-thumb-2')));
      await settleIo(tester, rounds: 6);
      expect(find.text('3 / 3'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('a single photo is "Preview", with no position and no × on its thumb',
        (tester) async {
      phone(tester);
      await open(tester, count: 1);

      expect(find.text('Preview'), findsOneWidget);
      expect(find.textContaining(' / '), findsNothing);
      // Only the sheet's own close: the thumb's × would be a second way out
      // of the same place.
      expect(find.byIcon(Icons.close_rounded), findsOneWidget);
      expect(find.byTooltip('Close without sending'), findsOneWidget);
    });

    testWidgets('closing sends nothing', (tester) async {
      phone(tester);
      await open(tester, count: 1);
      await tester.tap(find.byTooltip('Close without sending'));
      await settleIo(tester, rounds: 6);
      expect(result, isFalse);
      expect(list, hasLength(1), reason: 'what was picked stays put');
    });

    testWidgets('Send says it is for all of them, and sends', (tester) async {
      phone(tester);
      final semantics = tester.ensureSemantics();
      await open(tester);

      // The count rides on the button.
      expect(find.descendant(of: find.byKey(const Key('photos-send')), matching: find.text('3')),
          findsOneWidget);
      expect(find.bySemanticsLabel('Send 3 photos'), findsOneWidget);
      await tester.tap(find.byKey(const Key('photos-send')));
      await settleIo(tester, rounds: 6);
      expect(result, isTrue);
      semantics.dispose();
    });

    testWidgets("× takes one out, in the list the chat reads afterwards", (tester) async {
      phone(tester);
      await open(tester);
      final second = list[1];

      await tester.tap(find.descendant(
          of: find.byKey(const ValueKey('preview-thumb-1')),
          matching: find.byIcon(Icons.close_rounded)));
      await settleIo(tester, rounds: 6);

      expect(list, hasLength(2));
      expect(list, isNot(contains(second)));
      expect(find.text('2 photos'), findsOneWidget);
      expect(find.byKey(const ValueKey('preview-thumb-2')), findsNothing);
    });

    testWidgets('+ asks only for the room that is left, and adds what comes', (tester) async {
      phone(tester);
      more = await photos(tester, 5);
      await open(tester, count: 3, max: 4);

      await tester.tap(find.byTooltip('Add more photos'));
      await settleIo(tester, rounds: 6);

      expect(askedFor, 1, reason: '4 at most, 3 already');
      expect(list, hasLength(4), reason: 'an older gallery that hands back more is cut');
      // Full: nothing left to add.
      expect(find.byTooltip('Add more photos'), findsNothing);
      // The one just added is the one in view.
      expect(find.text('4 / 4'), findsOneWidget);
      more = const [];
    });

    testWidgets('the caption says whom it goes to, and counts only near the limit',
        (tester) async {
      phone(tester);
      await open(tester, count: 1);
      expect(find.widgetWithText(TextField, 'Add a caption (optional)'), findsOneWidget);
      // "0/1000" under an empty field is noise.
      expect(find.textContaining('/1000'), findsNothing);

      await tester.enterText(find.byType(TextField), 'Front, back and the box');
      await tester.pump();
      expect(find.textContaining('/1000'), findsNothing);

      await tester.enterText(find.byType(TextField), 'x' * 950);
      await tester.pump();
      expect(find.text('950/1000'), findsOneWidget);
      expect(caption.text, hasLength(950));
    });

    testWidgets('the caption of several is for the first, and is the same height',
        (tester) async {
      phone(tester);
      await open(tester, count: 3);
      expect(find.widgetWithText(TextField, 'Add a caption to the first photo (optional)'),
          findsOneWidget);
      // The longer hint stays on one line: it used to wrap, and the field of
      // several photos stood a line taller than a single photo's.
      expect(tester.getSize(find.byType(TextField)).height, lessThan(60));
    });

    testWidgets('fits a 320dp phone at a large text size, long name and all', (tester) async {
      phone(tester, size: const Size(320, 640), textScale: 1.3);
      await open(tester, recipient: 'Java House of Electronics and Fine Home Goods Trading');

      expect(tester.takeException(), isNull);
      expect(tester.getRect(find.byKey(const Key('photos-send'))).bottom, lessThanOrEqualTo(640));
    });

    testWidgets('a window shorter than 320dp does not throw (landscape, split screen)',
        (tester) async {
      // 30% of it is under the stage's 96dp floor: clamp throws when its
      // bounds cross.
      phone(tester, size: const Size(640, 300), keyboard: 120);
      await open(tester);
      expect(tester.takeException(), isNull);
      expect(find.byKey(const Key('photos-send')), findsOneWidget);
    });

    testWidgets('each thumbnail says which photo it is, and which is open', (tester) async {
      phone(tester);
      final semantics = tester.ensureSemantics();
      await open(tester);
      expect(find.bySemanticsLabel('Photo 1 of 3'), findsOneWidget);
      expect(find.bySemanticsLabel('Photo 3 of 3'), findsOneWidget);
      final open1 = tester.getSemantics(find.bySemanticsLabel('Photo 1 of 3'));
      final other = tester.getSemantics(find.bySemanticsLabel('Photo 3 of 3'));
      expect(open1.hasFlag(SemanticsFlag.isSelected), isTrue, reason: 'the one in view');
      expect(other.hasFlag(SemanticsFlag.isSelected), isFalse);
      expect(open1.hasFlag(SemanticsFlag.isButton), isTrue);
      semantics.dispose();
    });

    testWidgets('with the keyboard up, the photo gives way and Send stays above it',
        (tester) async {
      phone(tester, size: const Size(360, 640), keyboard: 280);
      await open(tester);

      expect(tester.takeException(), isNull);
      final send = tester.getRect(find.byKey(const Key('photos-send')));
      expect(send.bottom, lessThanOrEqualTo(640 - 280),
          reason: 'Send must not hide behind the keyboard');
      expect(send.top, greaterThan(0));
    });
  });

  group('the message sheet', () {
    String? picked;
    bool closed = false;

    Future<void> open(
      WidgetTester tester, {
      String sender = 'You',
      bool mine = true,
      String preview = 'Nimepata credits zingine',
      IconData? kindIcon,
      List<ChatMessageAction>? actions,
    }) async {
      picked = null;
      closed = false;
      await tester.pumpWidget(MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: ElevatedButton(
                onPressed: () async {
                  picked = await showChatMessageActions(
                    context,
                    sender: sender,
                    mine: mine,
                    preview: preview,
                    kindIcon: kindIcon,
                    actions: actions ??
                        const [
                          ChatMessageAction(id: 'reply', icon: Icons.reply_rounded, title: 'Reply'),
                          ChatMessageAction(
                              id: 'edit',
                              icon: Icons.edit_rounded,
                              title: 'Edit',
                              color: Colors.green),
                          ChatMessageAction(
                              id: 'delete',
                              icon: Icons.delete_outline_rounded,
                              title: 'Unsend',
                              subtitle: 'Removes it for everyone',
                              destructive: true,
                              tileKey: Key('unsend-tile')),
                        ],
                  );
                  closed = true;
                },
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ));
      await tester.tap(find.text('open'));
      for (var i = 0; i < 8; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
    }

    testWidgets('quotes the message with who said it, and offers what can be done',
        (tester) async {
      phone(tester);
      await open(tester);

      final card = find.byType(ChatQuoteCard);
      expect(card, findsOneWidget);
      expect(find.descendant(of: card, matching: find.text('You')), findsOneWidget);
      expect(find.descendant(of: card, matching: find.text('Nimepata credits zingine')),
          findsOneWidget);
      expect(find.text('Reply'), findsOneWidget);
      expect(find.text('Edit'), findsOneWidget);
      expect(find.text('Unsend'), findsOneWidget);
      expect(find.text('Removes it for everyone'), findsOneWidget);
    });

    testWidgets('pops the id of the action tapped', (tester) async {
      phone(tester);
      await open(tester);
      await tester.tap(find.text('Reply'));
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(picked, 'reply');
    });

    testWidgets('Unsend is set apart from the actions beside which it used to sit',
        (tester) async {
      phone(tester);
      await open(tester);
      final edit = tester.getRect(find.text('Edit'));
      final unsend = tester.getRect(find.text('Unsend'));
      // Its own group, under a gap: the one action that cannot be undone is
      // not the next row after the harmless ones.
      expect(unsend.top - edit.bottom, greaterThan(40));
    });

    testWidgets('dismissing it pops nothing', (tester) async {
      phone(tester);
      await open(tester);
      await tester.tapAt(const Offset(195, 40));
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(closed, isTrue);
      expect(picked, isNull);
    });

    testWidgets('a photo is marked as one, a long message is held to three lines',
        (tester) async {
      phone(tester);
      await open(tester,
          sender: 'Arnold',
          mine: false,
          kindIcon: Icons.photo_camera_rounded,
          preview: 'Front, back and the box. ' * 20);
      expect(find.descendant(of: find.byType(ChatQuoteCard), matching: find.byIcon(Icons.photo_camera_rounded)),
          findsOneWidget);
      final text = tester.widget<Text>(find.descendant(
          of: find.byType(ChatQuoteCard), matching: find.textContaining('Front, back')));
      expect(text.maxLines, 3);
      expect(text.overflow, TextOverflow.ellipsis);
      expect(tester.takeException(), isNull);
    });

    testWidgets('four actions and a long message fit a 320dp phone at a large text size',
        (tester) async {
      phone(tester, size: const Size(320, 480), textScale: 1.3);
      await open(tester,
          preview: 'Umeapply na acc ingine, ' * 8,
          actions: const [
            ChatMessageAction(id: 'reply', icon: Icons.reply_rounded, title: 'Reply'),
            ChatMessageAction(id: 'save', icon: Icons.download_rounded, title: 'Save to phone'),
            ChatMessageAction(id: 'edit', icon: Icons.edit_rounded, title: 'Edit'),
            ChatMessageAction(
                id: 'delete',
                icon: Icons.delete_outline_rounded,
                title: 'Unsend',
                subtitle: 'Removes it for everyone',
                destructive: true),
          ]);
      expect(tester.takeException(), isNull);
      // The actions scroll rather than overflow when they cannot all fit.
      expect(find.text('Reply'), findsOneWidget);
    });
  });

  group('the reply strip', () {
    Widget strip({String? to = 'Arnold', String preview = 'Yes, come today', IconData? kind,
            VoidCallback? onCancel}) =>
        MaterialApp(
          home: Scaffold(
            body: Align(
              alignment: Alignment.bottomCenter,
              child: ChatReplyStrip(
                  replyingTo: to, preview: preview, kindIcon: kind, onCancel: onCancel ?? () {}),
            ),
          ),
        );

    testWidgets('says whom it answers and what they said', (tester) async {
      phone(tester);
      await tester.pumpWidget(strip());
      expect(find.text('Replying to Arnold'), findsOneWidget);
      expect(find.text('Yes, come today'), findsOneWidget);
    });

    testWidgets('answering yourself is said that way, not "Replying to You"', (tester) async {
      phone(tester);
      await tester.pumpWidget(strip(to: null));
      expect(find.text('Replying to yourself'), findsOneWidget);
      expect(find.textContaining('Replying to You'), findsNothing);
    });

    testWidgets('a photo, voice note or document is marked as one', (tester) async {
      phone(tester);
      await tester.pumpWidget(strip(preview: 'Photo', kind: Icons.photo_camera_rounded));
      expect(find.byIcon(Icons.photo_camera_rounded), findsOneWidget);
      expect(find.text('Photo'), findsOneWidget);
    });

    testWidgets('× cancels the reply', (tester) async {
      phone(tester);
      var cancelled = false;
      await tester.pumpWidget(strip(onCancel: () => cancelled = true));
      await tester.tap(find.byTooltip('Cancel reply'));
      expect(cancelled, isTrue);
    });

    testWidgets('stays two lines however long the name and the words', (tester) async {
      phone(tester, size: const Size(320, 640), textScale: 1.3);
      await tester.pumpWidget(strip(
          to: 'Java House of Electronics and Fine Home Goods Trading Company Limited',
          preview: 'Yes, come today after four, the shop is on Moi Avenue opposite the Hilton ' * 3));
      expect(tester.takeException(), isNull);
      // It must not make the composer tall.
      expect(tester.getSize(find.byType(ChatReplyStrip)).height, lessThan(100));
    });
  });
}
