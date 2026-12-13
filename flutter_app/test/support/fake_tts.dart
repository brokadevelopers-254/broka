// test/support/fake_tts.dart
//
// Zeno's voice, played by hand. BrokaTts fetches audio from the backend and
// plays it through a platform player, neither of which exists in a test;
// this one only writes down what it was asked to say, and its sound starts,
// moves and stops when the test says so - which is what voice mode's
// captions follow (BrokaTts.playing and captionProgress).
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:broka/services/broka_tts.dart';

class HandPlayedTts implements BrokaTts {
  @override
  final ValueNotifier<bool> playing = ValueNotifier(false);

  @override
  final ValueNotifier<double?> captionProgress = ValueNotifier(null);

  @override
  VoidCallback? onStart;

  @override
  VoidCallback? onDone;

  @override
  void Function(TtsUnavailable reason)? onUnavailable;

  /// Everything it was asked to say, oldest first.
  final said = <String>[];

  Completer<void>? _saying;

  @override
  Future<void> init() async {}

  @override
  bool get isSpeaking => playing.value;

  @override
  Future<void> speak(String text, {String language = 'english'}) async {
    _end();
    said.add(text);
  }

  @override
  Future<void> speakToEnd(String text, {String language = 'english'}) {
    _end();
    said.add(text);
    return (_saying = Completer<void>()).future;
  }

  /// The sound of the line being said begins, from its first word.
  void start() {
    captionProgress.value = 0;
    playing.value = true;
    onStart?.call();
  }

  /// [fraction] of it has been said.
  void reach(double fraction) => captionProgress.value = fraction;

  /// It has all been said.
  void finish() {
    captionProgress.value = null;
    playing.value = false;
    onDone?.call();
    _end();
  }

  @override
  Future<void> stop() async {
    captionProgress.value = null;
    playing.value = false;
    _end();
  }

  void _end() {
    final s = _saying;
    _saying = null;
    if (s != null && !s.isCompleted) s.complete();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// What of [line] can be read in voice mode's captions: the words drawn, not
/// those still to come (laid out already, but clear). Null when [line] is
/// not in the captions at all.
String? captionShown(WidgetTester tester, String line) {
  // The captions are one Text.rich, inside the sphere, whose spans are the
  // words said and the words to come - not the chat under the voice view,
  // which writes the same reply out on its own.
  final captions = tester.widgetList<Text>(find.descendant(
    of: find.byKey(const Key('zeno-voice-words')),
    matching: find.byWidgetPredicate((w) =>
        w is Text &&
        w.textSpan is TextSpan &&
        (w.textSpan! as TextSpan).text == null &&
        w.textSpan!.toPlainText() == line),
  ));
  if (captions.isEmpty) return null;
  // The newest, when one is fading out under it.
  final spans = (captions.last.textSpan! as TextSpan).children!;
  return (spans.first as TextSpan).text;
}
