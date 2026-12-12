// What Zeno offers first on a screen it knows (2026-12-13).
//
// The user should feel Zeno knows what they are doing, without having to
// explain their screen. On Home that is finding something to buy; on
// Escrow Services, understanding escrow and using an independent provider -
// as a buyer or as a seller. Shown when the user turns to Zeno, never pushed
// at them: Text Mode's opening, voice mode's greeting and tip, a line on the
// orb's "voice or text?" card. Elsewhere, Zeno opens as it always has.
//
// The suggestions are sent exactly as typed. The escrow ones are the
// written walkthrough's own openers (backend zeno_assistant/
// escrow_walkthrough.py): no model writes those steps. "Help me find a
// listing" names nothing to find, so Zeno asks what before any hunt
// (intents.detect_fast).
import 'zeno_session.dart' show ZenoScreenContext;

class ZenoScreenHelp {
  const ZenoScreenHelp._({
    required this.heading,
    required this.body,
    required this.selectorLine,
    required this.suggestions,
    required this.voiceHints,
  });

  /// The opening, in two parts: a question in Zeno's voice, and what it
  /// can do here.
  final String heading;
  final String body;

  /// Under "How would you like to use Zeno?".
  final String selectorLine;

  /// Replies to tap before anything has been said, sent as if typed.
  final List<String> suggestions;

  /// Voice mode's examples of what to say; the first is its one-time tip.
  final List<String> voiceHints;

  static const home = ZenoScreenHelp._(
    heading: 'Looking for something?',
    body: "Tell me what you need, your budget and location. I'll help you find relevant listings.",
    selectorLine: 'Looking for something? I can help you find it on BROKA.',
    suggestions: [
      'Help me find a listing',
      'Find something within my budget',
      'Compare available listings',
      'Help me choose between options',
    ],
    voiceHints: [
      '"I need a phone under 20K near Westlands"',
      '"Help me find a listing"',
    ],
  );

  static const escrowServices = ZenoScreenHelp._(
    heading: 'Need help with escrow?',
    body: 'I can explain how escrow works or guide you through using an independent escrow service.',
    selectorLine: 'Need help with escrow? I can explain it or guide you through it.',
    suggestions: [
      'Explain escrow',
      'Guide me through paying with escrow',
      "I'm selling. How do I receive money through escrow?",
    ],
    voiceHints: [
      '"Guide me through paying with escrow"',
      '"Explain escrow"',
    ],
  );

  /// What to offer on [screen], or null where Zeno opens as usual.
  static ZenoScreenHelp? of(ZenoScreenContext? screen) => switch (screen) {
        ZenoScreenContext.home => home,
        ZenoScreenContext.escrowServices => escrowServices,
        null => null,
      };
}
