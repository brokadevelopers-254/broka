// How Zeno says hello when voice mode or Text Mode opens (2026-12-12).
//
// Voice mode opened on "Hi Humphery, I'm listening. What can I do for
// you?" every time, and Text Mode on the Zeno tab's paragraph about what
// Zeno can do. Said once, either is fine; said every time, it is a machine.
// Now a greeting is picked from lines written for the time of day in
// Nairobi and for whether the user is speaking or typing - never the one
// picked last time - with the user's first name in most of them. Written,
// not generated: there before any network, and free.
//
// Each is two parts, drawn as the voice screen draws its greeting: a line
// in white and a question in Zeno's violet. Since 2026-12-13 every one ends
// with a question the user can answer in a few words: Zeno opens the
// conversation with it (zeno_screen_help.dart).
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show visibleForTesting;

typedef ZenoGreeting = ({String line, String ask});

class ZenoGreetings {
  ZenoGreetings._();

  /// [voice]: the user is about to speak, not type.
  static ZenoGreeting next({
    required bool voice,
    String firstName = '',
    String language = 'english',
    DateTime? now,
    math.Random? random,
  }) {
    final pool = _pool(voice: voice, swahili: language == 'swahili', now: now ?? DateTime.now());
    final r = random ?? _random;
    var i = r.nextInt(pool.length);
    // Never the same one twice running.
    if (pool.length > 1 && _last == pool[i].$1) i = (i + 1 + r.nextInt(pool.length - 1)) % pool.length;
    _last = pool[i].$1;
    return (line: _named(pool[i].$1, firstName), ask: _named(pool[i].$2, firstName));
  }

  static final _random = math.Random();
  static String? _last;

  @visibleForTesting
  static void debugReset() => _last = null;

  /// "{name}" filled in, or taken out with what joins it.
  static String _named(String s, String name) {
    final n = name.trim();
    if (n.isNotEmpty) return s.replaceAll('{name}', n);
    return s.replaceAll(RegExp(r',? \{name\}'), '').replaceAll('{name}', '');
  }

  static List<(String, String)> _pool({required bool voice, required bool swahili, required DateTime now}) {
    // The phone's clock, in Kenya: Nairobi is UTC+3 all year.
    final hour = now.toUtc().add(const Duration(hours: 3)).hour;
    final month = now.toUtc().add(const Duration(hours: 3)).month;
    final part = hour < 5
        ? _Part.night
        : hour < 12
            ? _Part.morning
            : hour < 17
                ? _Part.afternoon
                : hour < 22
                    ? _Part.evening
                    : _Part.night;
    if (swahili) {
      return [
        ...switch (part) {
          _Part.morning => const [('Habari ya asubuhi, {name}!', 'Leo tufanye nini?')],
          _Part.afternoon => const [('Habari ya mchana, {name}!', 'Nikusaidie na nini?')],
          _Part.evening => const [('Jioni njema, {name}!', 'Siku yako ilikuwaje?')],
          _Part.night => const [('Bado uko macho, {name}?', 'Nikusaidie na nini?')],
        },
        ('Sasa {name}!', 'Nikutafutie nini leo?'),
        ('Karibu tena, {name}!', 'Unatafuta nini leo?'),
        ('Mambo, {name}!', 'Nikuangalilie bei ya kitu?'),
      ];
    }
    return [
      ...switch (part) {
        _Part.morning => const [
            ('Good morning, {name}!', "What's on today's list?"),
            ('Morning, {name}!', 'Coffee first, or deals first?'),
          ],
        _Part.afternoon => const [
            ('Good afternoon, {name}!', 'What can I find for you?'),
            ('Afternoon, {name}.', "What's on your mind?"),
          ],
        _Part.evening => const [
            ('Good evening, {name}!', 'How was your day?'),
            ('Evening, {name}.', 'Anything I can sort out before tomorrow?'),
          ],
        _Part.night => const [
            ('Up late, {name}?', "I'm here - what do you need?"),
          ],
      },
      if (voice) ...const [
        ('Good to hear your voice!', 'How are you?'),
        ("I'm all ears, {name}.", 'What are we working on?'),
      ] else ...const [
        ('Good to see you, {name}!', 'How can I help?'),
        ('Hey {name}!', 'Want me to find something, or check a price?'),
        // Typed only: voice is English only (zenoVoiceLanguage), and the
        // English voice reads "Karibu" and "Niaje" badly.
        ('Karibu, {name}!', "What are you after today?"),
        ('Niaje, {name}!', 'Want a quick price check on something?'),
      ],
      if (month == 12) ('Festive season is here, {name}!', 'Shopping for gifts?'),
      if (month == 1) ('Happy new year, {name}!', 'Anything you want to sell or find this month?'),
    ];
  }
}

enum _Part { morning, afternoon, evening, night }
