// Zeno opening the conversation (2026-12-13).
//
// The first version of this file offered fixed suggestions on Home and
// Escrow Services: "Looking for something?" over four buttons. Seen on a
// phone, that was a menu, not Zeno. Now Zeno speaks first, in Text Mode and
// in voice mode, with one short question about what the user is likely
// doing there - one they can answer in a word or two ("a phone", "I'm
// buying"). The opener is part of the conversation that follows: the next
// turn's history starts with it, so "a phone" is an answer, not a riddle.
//
// On Escrow Services the question is the escrow walkthrough's own - "are
// you buying or selling?" (backend escrow_walkthrough._ASK_ROLE) - so the
// reply is taken up by the written, step-by-step guide, not by a model.
// Elsewhere Zeno opens with a greeting for the time of day
// (zeno_greetings.dart).
//
// Written, not generated: instant, free, there before the network is. A
// different one each time, never the same twice running.
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show visibleForTesting;

import 'zeno_greetings.dart';
import 'zeno_session.dart' show ZenoScreenContext;

/// What Zeno says first, and the short answers it offers to tap (Text
/// Mode only - in voice the user just says it).
typedef ZenoOpener = ({String text, List<String> replies});

class ZenoScreenHelp {
  ZenoScreenHelp._();

  /// Under "How would you like to use Zeno?" on the screens Zeno knows.
  static String? selectorLine(ZenoScreenContext? screen) => switch (screen) {
        ZenoScreenContext.home => 'Looking for something? I can help you find it on BROKA.',
        ZenoScreenContext.escrowServices => 'Need help with escrow? I can explain it or guide you through it.',
        null => null,
      };

  /// The walkthrough's question (backend escrow_walkthrough._ASK_ROLE): an
  /// escrow opener must end with it, word for word, for "I'm buying" to be
  /// read as the answer.
  static const escrowQuestion = 'are you buying or selling?';

  static final _random = math.Random();
  static String? _last;

  @visibleForTesting
  static void debugReset() => _last = null;

  static ZenoOpener opener({
    required ZenoScreenContext? screen,
    required bool voice,
    String firstName = '',
    String language = 'english',
    DateTime? now,
    math.Random? random,
  }) {
    final r = random ?? _random;
    final sw = language == 'swahili';
    final List<String> pool;
    List<String> replies = const [];
    switch (screen) {
      case ZenoScreenContext.home:
        pool = sw
            ? const [
                'Habari {name}! Unatafuta nini leo - simu, gari, au kitu cha nyumbani?',
                'Sasa {name}! Nikutafutie nini kwenye BROKA leo?',
              ]
            : voice
                ? const [
                    'Hi {name}! What are you shopping for today?',
                    "{name}, what can I find for you? Just the item is enough to start.",
                    'Hey {name}! Looking for something in particular today?',
                  ]
                : const [
                    'Hi {name}! What are you shopping for today - a phone, a car, something for the house?',
                    "{name}, what can I find for you on BROKA today? Just tell me the item - we'll sort the rest together.",
                    'Hey {name} 👋 Looking for anything in particular today?',
                  ];
      case ZenoScreenContext.escrowServices:
        // Every one ends with the walkthrough's question (escrowQuestion).
        pool = sw
            ? const [
                'Habari {name}! Nitakuongoza kulipa kwa escrow hatua kwa hatua. Kwanza - are you buying or selling?',
              ]
            : voice
                ? const [
                    "Hi {name}! Let's keep this deal safe. Are you buying or selling?",
                    "{name}, I'll guide you through escrow step by step. Are you buying or selling?",
                  ]
                : const [
                    "Hi {name}! I'll guide you through escrow, one step at a time. First - are you buying or selling?",
                    '{name}, paying or getting paid safely? I can walk you through it. First - are you buying or selling?',
                  ];
        replies = const ["I'm buying", "I'm selling", "What's escrow?"];
      case null:
        final g = ZenoGreetings.next(voice: voice, firstName: firstName, language: language, now: now, random: r);
        return (text: '${g.line} ${g.ask}', replies: const []);
    }
    var i = r.nextInt(pool.length);
    if (pool.length > 1 && _last == pool[i]) i = (i + 1 + r.nextInt(pool.length - 1)) % pool.length;
    _last = pool[i];
    return (text: _named(pool[i], firstName), replies: replies);
  }

  /// "{name}" filled in, or taken out with what joins it ("Hi {name}!" is
  /// "Hi!"; "{name}, what..." is "What...").
  static String _named(String s, String name) {
    final n = name.trim();
    if (n.isNotEmpty) return s.replaceAll('{name}', n);
    final out = s.replaceAll(RegExp(r',? \{name\}'), '').replaceFirst(RegExp(r'^\{name\},? ?'), '');
    return out.isEmpty ? out : out[0].toUpperCase() + out.substring(1);
  }
}
