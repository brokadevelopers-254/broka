// Zeno's voice pass of 2026-10-09:
//
//  - voice mode that stopped hearing the user. The microphone was paused
//    by Zeno's own reply: record's default takes Android's audio focus and
//    pauses on losing it, with no resume, and BrokaTts's player asks for
//    focus every time Zeno speaks - while the socket's KeepAlive kept the
//    session looking alive. A minute of silence also stopped the microphone
//    without a word, and words said while Zeno was thinking were dropped;
//  - Zeno checking in when the user goes quiet;
//  - Zeno's tour of BROKA for a new account (zeno_tour.dart);
//  - Zeno's orb on every screen, the way into voice from anywhere
//    (zeno_launcher.dart).
//
// And the pass of 2026-10-10: the tour's offer became Zeno's introduction,
// a conversation that makes the case for Premium (zeno_intro.dart), and
// Zeno calls itself the user's personal intelligent assistant.
//
// The fixes' tests - the microphone's, Deepgram's utterance end, and
// words said while Zeno is thinking - failed on the code before this pass
// ("quiet is not a stall" is the guard that keeps the watchdog honest).

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:record/record.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:broka/features/zeno_assistant/presentation/zeno_intro_chat.dart';
import 'package:broka/features/premium/domain/premium.dart';
import 'package:broka/features/zeno_assistant/presentation/zeno_launcher.dart';
import 'package:broka/features/zeno_assistant/presentation/zeno_mode_selector.dart';
import 'package:broka/features/zeno_assistant/presentation/zeno_session_host.dart';
import 'package:broka/features/zeno_assistant/presentation/zeno_text_chat.dart';
import 'package:broka/features/zeno_assistant/zeno_check_ins.dart';
import 'package:broka/features/zeno_assistant/zeno_intro.dart';
import 'package:broka/features/zeno_assistant/zeno_session.dart';
import 'package:broka/features/zeno_assistant/zeno_tour.dart';
import 'package:broka/features/zeno_assistant/zeno_voice_sound.dart';
import 'package:broka/features/buy_agent/presentation/widgets/agent_motion.dart' show AgentScanCard;
import 'package:broka/screens/listing_search_screen.dart';
import 'package:broka/screens/settings_screen.dart';
import 'package:broka/screens/zeno_screen.dart';
import 'package:broka/services/api_service.dart';
import 'package:broka/services/broka_tts.dart';
import 'package:broka/services/deepgram_stt_service.dart';
import 'package:broka/services/realtime_stt.dart';
import 'package:broka/services/zeno_chat_store.dart';
import 'package:broka/services/zeno_voice_controller.dart';

import 'support/fake_api.dart';
import 'support/fake_voice.dart';

/// Check-ins that say which they are, so the ladder can be read off.
class _NamedLines extends ZenoCheckIns {
  @override
  ZenoLine checkIn(ZenoQuietMoment moment, {required int nudge, String? firstName, String language = 'english'}) =>
      ZenoLine('check-in ${moment.name} $nudge', 'english');

  @override
  ZenoLine resting({String? firstName, String language = 'english'}) => const ZenoLine('resting', 'english');
}

/// A tour host that only writes down what the tour asked of it.
class _Host implements ZenoTourHost {
  final opened = <String>[];
  final said = <String>[];
  final hunted = <String>[];
  var plans = 0;

  @override
  Future<void> tourNavigate(String destination) async => opened.add(destination);

  @override
  Future<void> tourSay(String text, String language) async => said.add(text);

  @override
  void tourStopSpeaking() {}

  @override
  Future<void> tourFindForMe(String query) async => hunted.add(query);

  @override
  Future<void> tourListen() async {}

  @override
  Future<void> tourOpenPlans() async => plans++;
}

/// Lets every zero-length timer the introduction sets run.
Future<void> settle() async {
  for (var i = 0; i < 40; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

/// Taps the introduction's reply that reads [label].
void tapReply(ZenoIntro intro, String label) =>
    intro.choose(intro.replies.firstWhere((r) => r.label == label));

void main() {
  setUpAll(() {
    installFakeApi();
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    for (final name in ['xyz.luan/audioplayers', 'xyz.luan/audioplayers.global']) {
      messenger.setMockMethodCallHandler(MethodChannel(name), (_) async => null);
    }
    // Zeno's voice listens to its player's events from the first thing it
    // says; nothing plays here.
    messenger.setMockMethodCallHandler(const MethodChannel('xyz.luan/audioplayers.global/events'), (_) async => null);
    // Its player is made once, here, rather than inside whichever test
    // speaks first: the player's own event channel has no plugin here
    // either, and its name is the player's id.
    BrokaTts.instance;
  });

  setUp(() {
    clearFakeRequests();
    SharedPreferences.setMockInitialValues({});
    ZenoLauncherPrefs.reset();
    // No audio plays here, and a reply read aloud waits for it: Zeno's
    // voice is off in these tests unless one turns it on.
    ZenoVoiceSound.debugReset();
    ZenoVoiceSound.on.value = false;
  });

  tearDown(() {
    setFakeRoute(null);
    ApiService.currentUserId = null;
    ApiService.currentUserName = null;
  });

  // ── The microphone ─────────────────────────────────────────────────────────

  group('the microphone is not lost', () {
    ZenoVoiceController controller(FakeRecorder mic, {List<FakeSocket>? sockets, Duration? stallAfter,
        List<Uri>? uris, List<String>? heard}) {
      return ZenoVoiceController(
        onSubmit: (t) async => heard?.add(t),
        languageKey: () => 'english',
        stallAfter: stallAfter ?? const Duration(seconds: 4),
        service: DeepgramSttService(
          microphone: MicrophoneSource(recorder: mic),
          fetchToken: () async => 't',
          connect: (uri, __) {
            uris?.add(uri);
            final s = FakeSocket();
            sockets?.add(s);
            return s;
          },
        ),
      );
    }

    test("Zeno's own voice cannot pause it", () async {
      // record's default (AudioInterruptionMode.pause) paused capture for
      // good the first time BrokaTts's player took the audio focus - the
      // first time Zeno answered.
      final mic = FakeRecorder();
      final c = controller(mic);
      await c.open();
      expect(mic.lastConfig!.audioInterruption, AudioInterruptionMode.none);
      c.dispose();
    });

    test('a microphone that stops sending audio is opened again, and what was said stays', () async {
      final mic = FakeRecorder();
      final sockets = <FakeSocket>[];
      final c = controller(mic, sockets: sockets, stallAfter: const Duration(milliseconds: 200));
      await c.open();
      for (var i = 0; i < 4; i++) {
        mic.emit(pcmOfMs(40));
        await Future<void>.delayed(const Duration(milliseconds: 40));
      }
      sockets.last.emit(deepgramResults('a phone under', isFinal: true));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(c.transcript.text, 'a phone under');

      // The platform pauses the recorder; the socket stays up on its own.
      for (var waited = 0; mic.startCount < 2 && waited < 2000; waited += 20) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(mic.startCount, 2, reason: 'the microphone was opened again');
      // The new recorder delivers audio again, and that is the end of it.
      for (var i = 0; i < 10; i++) {
        mic.emit(pcmOfMs(40));
        await Future<void>.delayed(const Duration(milliseconds: 40));
      }
      expect(mic.startCount, 2);
      expect(c.isOpen, isTrue);
      expect(c.state, isNot(VoiceSessionState.error));
      expect(c.transcript.text, 'a phone under', reason: 'nothing already said is lost');

      // ...and what is said now is heard.
      sockets.last.emit(deepgramResults('20K', isFinal: true));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(c.transcript.text, 'a phone under 20K');
      c.dispose();
    });

    test('a microphone that never comes back says so instead of "listening"', () async {
      final mic = FakeRecorder();
      final c = controller(mic, stallAfter: const Duration(milliseconds: 150));
      await c.open();
      mic.emit(pcmOfMs(40));
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      expect(c.state, VoiceSessionState.error);
      expect(c.errorMessage, contains('microphone'));
      expect(mic.startCount, 1 + ZenoVoiceController.maxStallRestarts);
      c.dispose();
    });

    test('quiet is not a stall: frames of silence keep coming, and nothing restarts', () async {
      final mic = FakeRecorder();
      final c = controller(mic, stallAfter: const Duration(milliseconds: 200));
      await c.open();
      for (var i = 0; i < 15; i++) {
        mic.emit(pcmOfMs(40, amplitude: 0));
        await Future<void>.delayed(const Duration(milliseconds: 40));
      }
      expect(mic.startCount, 1);
      expect(c.state, VoiceSessionState.listening);
      c.dispose();
    });

    test("Deepgram ends an utterance after a second without words, whatever the room sounds like", () async {
      // Endpointing waits for silence a street never gives it: the words sat
      // in the box, never sent. UtteranceEnd was handled but never asked for.
      final uris = <Uri>[];
      final sockets = <FakeSocket>[];
      final heard = <String>[];
      final c = controller(FakeRecorder(), uris: uris, sockets: sockets, heard: heard);
      await c.open();
      expect(uris.single.queryParameters['utterance_end_ms'], '1000');

      sockets.last.emit(deepgramResults('find me a sofa', isFinal: true));
      sockets.last.emit({'type': 'UtteranceEnd', 'last_word_end': 1.4});
      await Future<void>.delayed(const Duration(milliseconds: 1100));
      expect(heard, ['find me a sofa']);
      c.dispose();
    });
  });

  // ── The session ────────────────────────────────────────────────────────────

  late ZenoSession session;

  Widget app({Widget? home, ZenoCheckIns? checkIns, RealtimeSttProvider Function()? voice}) {
    session = ZenoSession(checkIns: checkIns, voiceService: voice);
    return MaterialApp(
      home: home ?? const Scaffold(body: Center(child: Text('Home'))),
      navigatorObservers: [session.routes],
      builder: (context, child) => ZenoSessionHost(session: session, child: child!),
      onGenerateRoute: (s) => MaterialPageRoute(
        settings: s,
        builder: (_) => Scaffold(body: Text('route ${s.name} ${s.arguments ?? ''}')),
      ),
    );
  }

  Future<void> run(WidgetTester tester, Duration total, {Duration step = const Duration(milliseconds: 50)}) async {
    final end = tester.binding.clock.now().add(total);
    while (tester.binding.clock.now().isBefore(end)) {
      await tester.pump(step);
    }
  }

  Future<void> letTeardownFinish(WidgetTester tester) async {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 200)));
    await run(tester, const Duration(milliseconds: 200));
  }

  List<String> said() => [
        for (final r in fakeRequests)
          if (r.uri.path == '/zeno/assistant/turn') (r.json as Map)['message'] as String,
      ];

  group('the session', () {
    late FakeSocket socket;
    late FakeRecorder mic;

    RealtimeSttProvider fakeVoice() {
      socket = FakeSocket();
      mic = FakeRecorder();
      var first = true;
      return DeepgramSttService(
        microphone: MicrophoneSource(recorder: mic),
        fetchToken: () async => 't',
        connect: (_, __) {
          if (!first) socket = FakeSocket();
          first = false;
          return socket;
        },
      );
    }

    Future<void> openVoice(WidgetTester tester) async {
      final voice = fakeVoice();
      await session.start(service: voice, muted: true);
      await run(tester, const Duration(milliseconds: 900));
    }

    Future<void> say(WidgetTester tester, String words, {Duration then = const Duration(seconds: 2)}) async {
      socket.emit(deepgramResults(words, isFinal: true, speechFinal: true));
      await run(tester, then);
    }

    testWidgets('said while Zeno is still answering: sent after the answer, not lost', (tester) async {
      var turn = 0;
      setFakeRoute((uri) {
        if (uri.path != '/zeno/assistant/turn') return null;
        turn++;
        return turn == 1
            ? const FakeResponse({'reply': 'Which kind of phone?', 'action': null}, delay: Duration(seconds: 3))
            : {'reply': 'Got it - under 20K.', 'action': null};
      });
      await tester.pumpWidget(app());
      await openVoice(tester);

      await say(tester, 'find me a phone', then: const Duration(milliseconds: 1200));
      expect(session.thinking, isTrue);
      await say(tester, 'under 20K', then: const Duration(seconds: 5));

      expect(said(), ['find me a phone', 'under 20K']);
      expect(session.reply, 'Got it - under 20K.');
      session.end();
      await letTeardownFinish(tester);
    });

    testWidgets('a silence in voice mode: Zeno checks in, asks again, then says it is stepping back',
        (tester) async {
      setFakeRoute((uri) => uri.path == '/zeno/assistant/turn'
          ? {'reply': 'Hi! What are you looking for today?', 'action': null}
          : null);
      await tester.pumpWidget(app(checkIns: _NamedLines()));
      await openVoice(tester);
      await say(tester, 'hi zeno');
      expect(session.reply, 'Hi! What are you looking for today?');

      await tester.pump(ZenoSession.checkInAfter);
      expect(session.reply, 'check-in afterQuestion 0');
      expect(mic.running, isTrue, reason: 'still listening for the answer');

      await tester.pump(ZenoSession.checkInAgainAfter);
      expect(session.reply, 'check-in afterQuestion 1');
      expect(mic.running, isTrue);

      await tester.pump(ZenoSession.restAfter);
      await letTeardownFinish(tester);
      expect(session.reply, 'resting');
      expect(mic.running, isFalse, reason: 'the speech provider bills by the minute');
      expect(session.isActive, isTrue);
      expect(find.text('TAP TO TALK'), findsOneWidget);
      session.end();
      await run(tester, const Duration(milliseconds: 400));
    });

    testWidgets('anything said starts the check-ins over', (tester) async {
      setFakeRoute((uri) => uri.path == '/zeno/assistant/turn' ? {'reply': 'Sure.', 'action': null} : null);
      await tester.pumpWidget(app(checkIns: _NamedLines()));
      await openVoice(tester);
      await tester.pump(ZenoSession.checkInAfter);
      // Zeno opened with a question: the check-in follows it.
      expect(session.reply, 'check-in afterQuestion 0');

      await say(tester, 'show me sofas');
      expect(session.reply, 'Sure.');
      await tester.pump(ZenoSession.checkInAfter);
      expect(session.reply, 'check-in afterReply 0', reason: 'the first check-in again, not the second');
      expect(mic.running, isTrue);
      session.end();
      await letTeardownFinish(tester);
    });

    testWidgets('"show me around", said, starts the tour', (tester) async {
      await tester.pumpWidget(app());
      await openVoice(tester);
      await say(tester, 'can you show me around', then: const Duration(seconds: 1));
      expect(session.tour.phase, ZenoTourPhase.step);
      expect(said(), isEmpty, reason: 'no model needed for that');
      expect(find.text('ZENO TOUR · 1 OF 6'), findsOneWidget);

      // And it hears "next" and "stop".
      await say(tester, 'next', then: const Duration(seconds: 2));
      expect(session.tour.index, 1);
      expect(find.byType(ListingSearchScreen), findsOneWidget);
      await say(tester, 'stop the tour', then: const Duration(seconds: 1));
      expect(session.tour.active, isFalse);
      session.end();
      await letTeardownFinish(tester);
    });
  });

  group('ZenoCheckIns', () {
    test('never the same line twice in a row, with the name some of the time', () {
      final lines = ZenoCheckIns();
      final said = [
        for (var i = 0; i < 40; i++)
          lines.checkIn(ZenoQuietMoment.afterReply, nudge: 0, firstName: 'Xavier').text,
      ];
      for (var i = 1; i < said.length; i++) {
        expect(said[i], isNot(said[i - 1]));
      }
      expect(said.any((l) => l.contains('Xavier')), isTrue);
      expect(said.toSet().length, greaterThan(2));
    });

    test('no name, no line that needs one', () {
      final lines = ZenoCheckIns();
      for (var i = 0; i < 30; i++) {
        expect(lines.checkIn(ZenoQuietMoment.afterQuestion, nudge: 0).text, isNot(contains('{name}')));
        expect(lines.resting().text, isNot(contains('{name}')));
      }
    });

    test('the second check-in asks whether the user is still there', () {
      final lines = ZenoCheckIns();
      for (var i = 0; i < 10; i++) {
        final t = lines.checkIn(ZenoQuietMoment.afterReply, nudge: 1).text.toLowerCase();
        expect(t.contains('still') || t.contains('ready'), isTrue, reason: t);
      }
    });

    test('Swahili and Sheng speakers hear Swahili', () {
      final lines = ZenoCheckIns();
      expect(lines.checkIn(ZenoQuietMoment.nothingYet, nudge: 1, language: 'sheng').language, 'swahili');
      expect(lines.resting(language: 'swahili').language, 'swahili');
      expect(lines.resting(language: 'luo').language, 'english');
    });

    test('what the silence follows', () {
      expect(ZenoCheckIns.momentAfter(null, docked: false), ZenoQuietMoment.nothingYet);
      expect(ZenoCheckIns.momentAfter('Want me to find one?', docked: false), ZenoQuietMoment.afterQuestion);
      expect(ZenoCheckIns.momentAfter('Opening your inbox.', docked: false), ZenoQuietMoment.afterReply);
      expect(ZenoCheckIns.momentAfter('Want me to find one?', docked: true), ZenoQuietMoment.browsing);
    });
  });

  // ── The tour ───────────────────────────────────────────────────────────────

  group('the tour', () {
    test('the commands people say to a guide, and not inside a request', () {
      expect(parseTourCommand('next'), ZenoTourCommand.next);
      expect(parseTourCommand('okay, continue'), ZenoTourCommand.next);
      expect(parseTourCommand('go back'), ZenoTourCommand.back);
      expect(parseTourCommand('say that again'), ZenoTourCommand.repeat);
      expect(parseTourCommand('okay stop'), ZenoTourCommand.stop);
      expect(parseTourCommand('not now'), ZenoTourCommand.stop);
      expect(parseTourCommand('yes please'), ZenoTourCommand.yes);
      expect(parseTourCommand('endelea'), ZenoTourCommand.next);
      expect(parseTourCommand('acha'), ZenoTourCommand.stop);
      expect(parseTourCommand("what's the next step to sell my old car"), isNull);
      expect(parseTourCommand('a laptop'), isNull);
    });

    test('a tour is asked for in so many words', () {
      expect(isTourRequest('Give me a tour'), isTrue);
      expect(isTourRequest('can you show me around'), isTrue);
      expect(isTourRequest('walk me through the app'), isTrue);
      expect(isTourRequest('nitembeze'), isTrue);
      expect(isTourRequest('find me a tour guide in Mombasa'), isFalse);
      expect(isTourRequest('show me phones'), isFalse);
    });

    test('step by step, by voice: next, back, again, and anything else ends it', () async {
      final host = _Host();
      final tour = ZenoTour(host, settle: Duration.zero);
      tour.begin(firstName: 'Xavier');
      await Future<void>.delayed(Duration.zero);
      expect(tour.phase, ZenoTourPhase.step);
      expect(host.opened, ['home']);
      expect(tour.handleSpeech('next'), isTrue);
      await Future<void>.delayed(Duration.zero);
      expect(host.opened, ['home', 'search']);
      expect(tour.handleSpeech('go back'), isTrue);
      await Future<void>.delayed(Duration.zero);
      expect(tour.index, 0);
      expect(tour.handleSpeech('how much does a listing cost?'), isFalse,
          reason: 'a real question is answered as usual');
      expect(tour.active, isFalse);
      tour.dispose();
    });

    test('the demo: what the user would love to buy is hunted with the Buying Agent', () async {
      final host = _Host();
      final tour = ZenoTour(host, settle: Duration.zero);
      tour.begin();
      for (var i = 0; i < tour.stepCount; i++) {
        tour.next();
        await Future<void>.delayed(Duration.zero);
      }
      expect(tour.phase, ZenoTourPhase.demo);
      expect(tour.handleSpeech('yes'), isTrue);
      expect(host.hunted, isEmpty, reason: '"yes" is not something to buy');
      expect(tour.handleSpeech('a PS5 under 50K'), isTrue);
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);
      expect(host.hunted, ['a PS5 under 50K']);
      expect(tour.phase, ZenoTourPhase.finale);
      expect(tour.demoRan, isTrue);
      tour.dispose();
    });

    test('Zeno calls itself a personal intelligent assistant - never a broker', () {
      for (final language in ['english', 'swahili']) {
        final script = ZenoIntroScript.forUser(firstName: 'Xavier', language: language);
        final lines = [
          for (final b in script.beats.values) ...b.lines,
          for (final b in script.beats.values) for (final r in b.replies) r.label,
        ];
        expect(lines.any((l) => l.toLowerCase().contains('broker') || l.contains('dalali')), isFalse);
        expect(script.opening, contains(language == 'english' ? 'personal intelligent assistant' : 'msaidizi wako binafsi'));
      }
      final tour = ZenoTourScript.forUser(firstName: 'Xavier');
      expect(tour.welcome, contains('personal intelligent assistant'));
      expect(ZenoTourScript.forUser(language: 'swahili').welcome, isNot(contains('dalali')));
    });

    test('every way through the introduction leads somewhere, and the case for Premium offers them all', () {
      for (final language in ['english', 'swahili']) {
        final script = ZenoIntroScript.forUser(language: language);
        for (final beat in script.beats.values) {
          expect(beat.replies.isNotEmpty || beat.asks, isTrue, reason: beat.id);
          for (final r in beat.replies) {
            expect(r.outcome != null || script.beats.containsKey(r.next), isTrue, reason: '${beat.id}: ${r.label}');
          }
        }
        final outcomes = {for (final r in script.beats['premium']!.replies) r.outcome};
        expect(outcomes, containsAll(ZenoIntroOutcome.values.where((o) => o != ZenoIntroOutcome.tryAgent)));
        expect(script.beats['premium']!.replies.any((r) => r.next == 'try'), isTrue);
        expect(script.beats['premium']!.card, ZenoIntroCard.premium);
        expect(script.beats['agent']!.card, ZenoIntroCard.hunt);
      }
    });

    test('a conversation: Zeno thinks, says each line, then offers replies; a tap moves it on', () async {
      final host = _Host();
      final tour = ZenoTour(host, settle: Duration.zero, introPace: 0);
      tour.offer(firstName: 'Xavier');
      final intro = tour.intro!;
      expect(intro.thinking, isTrue, reason: 'it thinks before it speaks');
      expect(intro.replies, isEmpty);
      await settle();
      expect(intro.messages.map((m) => m.text).first, "Hi Xavier! 👋 I'm Zeno - your personal intelligent assistant.");
      expect(intro.messages.length, 2);
      expect(intro.replies.map((r) => r.label), ['How does BROKA work?', 'What can you do?', 'Maybe later']);
      expect(host.said.first, startsWith("Hi Xavier!"), reason: 'and says it aloud');

      tapReply(intro, 'What can you do?');
      expect(intro.messages.last.fromZeno, isFalse, reason: "the user's reply is in the conversation");
      await settle();
      expect(intro.messages.last.card, ZenoIntroCard.powers);

      // "Yes" said out loud takes the reply Zeno would.
      expect(tour.handleSpeech('yes'), isTrue);
      await settle();
      expect(intro.beat!.id, 'agent');
      tapReply(intro, "And if it isn't listed yet?");
      await settle();
      tapReply(intro, 'How do I get all this?');
      await settle();
      expect(intro.messages.last.card, ZenoIntroCard.premium);
      tapReply(intro, 'Unlock Premium ✨');
      await settle();
      expect(intro.messages.last.text, "Great choice - let's get you set up.");
      expect(host.plans, 1);
      expect(tour.active, isFalse);
      tour.dispose();
    });

    test('a new account picks English or Kiswahili first; Kiswahili is text only', () async {
      final host = _Host();
      final chosen = <String>[];
      final tour = ZenoTour(host, settle: Duration.zero, introPace: 0, onLanguage: chosen.add);
      tour.offer(askLanguage: true);
      expect(tour.phase, ZenoTourPhase.language);
      await settle();
      expect(host.said, isEmpty, reason: 'nothing is said before the language is picked');

      tour.chooseLanguage('swahili');
      expect(chosen, ['swahili']);
      expect(tour.phase, ZenoTourPhase.welcome);
      expect(tour.voiced, isFalse);
      await settle();
      expect(tour.intro!.messages, isNotEmpty, reason: 'the introduction runs, in text');
      expect(host.said, isEmpty, reason: 'no voice mode in Kiswahili');
      tour.end();

      tour.offer(askLanguage: true);
      tour.chooseLanguage('english');
      expect(tour.voiced, isTrue);
      await settle();
      expect(host.said, isNotEmpty);
      tour.dispose();
    });

    test('"let me try it": what the user would love to buy is hunted, then the finale offers Premium', () async {
      final host = _Host();
      final tour = ZenoTour(host, settle: Duration.zero, introPace: 0);
      tour.offer();
      final intro = tour.intro!;
      await settle();
      tapReply(intro, 'What can you do?');
      await settle();
      tapReply(intro, 'Show me the Buying Agent');
      await settle();
      tapReply(intro, 'Let me try it');
      await settle();
      expect(intro.asking, isTrue);
      expect(tour.handleSpeech('a PS5 under 50K'), isTrue);
      await settle();
      expect(host.hunted, ['a PS5 under 50K']);
      expect(tour.phase, ZenoTourPhase.finale);
      expect(tour.demoRan, isTrue);
      expect(tour.line, contains('Premium'));
      tour.openPlans();
      expect(host.plans, 1);
      expect(tour.active, isFalse);
      tour.dispose();
    });

    test('"maybe later" ends it with a word; "show me around" takes the tour', () async {
      final host = _Host();
      final tour = ZenoTour(host, settle: Duration.zero, introPace: 0);
      tour.offer();
      await settle();
      tapReply(tour.intro!, 'Maybe later');
      await settle();
      expect(tour.active, isFalse);
      expect(host.said.last, contains('show me around'));

      tour.offer();
      await settle();
      tapReply(tour.intro!, 'What can you do?');
      await settle();
      tapReply(tour.intro!, 'How does selling work?');
      await settle();
      tapReply(tour.intro!, 'What does it cost?');
      await settle();
      tapReply(tour.intro!, 'Show me around the app');
      await settle();
      expect(tour.phase, ZenoTourPhase.step);
      expect(host.opened, ['home']);
      tour.dispose();
    });

    test('the app going away mid-line: what Zeno had to say is there, and the replies', () async {
      final host = _Host();
      final tour = ZenoTour(host, settle: Duration.zero);
      tour.offer();
      final intro = tour.intro!;
      expect(intro.messages, isEmpty);
      tour.hold();
      expect(intro.messages.length, 2);
      expect(intro.thinking, isFalse);
      expect(intro.replies, isNotEmpty);
      tour.dispose();
    });

    testWidgets('a new account: the first time Home is in front, Zeno introduces itself - once', (tester) async {
      ApiService.currentUserId = 'new-1';
      ApiService.currentUserName = 'Xavier Otieno';
      await ZenoTourStore.markNewAccount('new-1');
      await tester.pumpWidget(app());
      await run(tester, const Duration(seconds: 3));
      // English or Kiswahili first - before Zeno says a word.
      expect(session.tour.phase, ZenoTourPhase.language);
      expect(find.byKey(const Key('zeno-language-swahili')), findsOneWidget);
      await tester.tap(find.byKey(const Key('zeno-language-english')));
      await run(tester, const Duration(milliseconds: 300));
      expect(session.tour.phase, ZenoTourPhase.welcome);
      expect(find.byType(ZenoIntroChat), findsOneWidget);
      expect(find.text('MEET ZENO'), findsOneWidget);
      expect(session.tour.line, "Hi Xavier! 👋 I'm Zeno - your personal intelligent assistant.");
      expect(await ZenoTourStore.isPending('new-1'), isFalse, reason: 'offered once');

      // A conversation: Zeno's lines arrive after it has thought, then the
      // replies to tap.
      await run(tester, const Duration(seconds: 8));
      expect(find.text("Hi Xavier! 👋 I'm Zeno - your personal intelligent assistant."), findsOneWidget);
      expect(find.text('How does BROKA work?'), findsOneWidget);

      await tester.tap(find.byKey(const Key('zeno-intro-close')));
      await run(tester, const Duration(seconds: 1));
      expect(session.tour.active, isFalse);
      expect(find.byType(ZenoIntroChat), findsNothing);
    });

    testWidgets('the introduction makes its case and ends in the plans', (tester) async {
      ApiService.currentUserId = 'new-4';
      await ZenoTourStore.markNewAccount('new-4');
      await tester.pumpWidget(app());
      await run(tester, const Duration(milliseconds: 300));
      await run(tester, const Duration(seconds: 3));
      session.tour.chooseLanguage('english');
      await run(tester, const Duration(milliseconds: 300));
      expect(session.tour.phase, ZenoTourPhase.welcome);

      Future<void> reply(String label) async {
        await run(tester, const Duration(seconds: 12), step: const Duration(milliseconds: 100));
        await tester.tap(find.text(label));
        await run(tester, const Duration(milliseconds: 300));
      }

      await reply('What can you do?');
      await reply('Show me the Buying Agent');
      await run(tester, const Duration(seconds: 12), step: const Duration(milliseconds: 100));
      expect(find.byType(AgentScanCard), findsOneWidget, reason: 'the Buying Agent at work');
      await reply("And if it isn't listed yet?");
      await reply('How do I get all this?');
      await run(tester, const Duration(seconds: 12), step: const Duration(milliseconds: 100));
      expect(find.byKey(const Key('zeno-intro-premium')), findsOneWidget);
      expect(find.text('Chatting with Zeno stays free.'), findsOneWidget);
      expect(tester.takeException(), isNull);

      await tester.tap(find.text('Unlock Premium ✨'));
      await run(tester, const Duration(seconds: 5));
      expect(session.tour.active, isFalse);
      expect(find.text('route /premium '), findsOneWidget);
    });

    testWidgets('fits a 320dp phone at 1.3x text', (tester) async {
      tester.view.physicalSize = const Size(320, 568);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      ApiService.currentUserId = 'new-5';
      await ZenoTourStore.markNewAccount('new-5');
      await tester.pumpWidget(MediaQuery(
        data: const MediaQueryData(size: Size(320, 568), textScaler: TextScaler.linear(1.3)),
        child: app(),
      ));
      await run(tester, const Duration(seconds: 3));
      await tester.tap(find.byKey(const Key('zeno-language-english')));
      await run(tester, const Duration(seconds: 12), step: const Duration(milliseconds: 100));
      await tester.tap(find.text('What can you do?'));
      await run(tester, const Duration(seconds: 12), step: const Duration(milliseconds: 100));
      expect(find.text('Show me the Buying Agent'), findsOneWidget);
      expect(tester.takeException(), isNull);
      session.tour.end();
      await run(tester, const Duration(seconds: 1));
    });

    testWidgets("back closes the welcome, rather than leaving the app from under it", (tester) async {
      ApiService.currentUserId = 'new-3';
      await ZenoTourStore.markNewAccount('new-3');
      await tester.pumpWidget(app());
      await run(tester, const Duration(seconds: 3));
      session.tour.chooseLanguage('english');
      await run(tester, const Duration(milliseconds: 300));
      expect(session.tour.phase, ZenoTourPhase.welcome);
      final handled = await tester.binding.handlePopRoute();
      await run(tester, const Duration(seconds: 1));
      expect(handled, isTrue);
      expect(session.tour.active, isFalse);
      expect(find.text('Home'), findsOneWidget, reason: 'still on Home');
    });

    testWidgets('not over a screen sign-up was for: it waits for Home', (tester) async {
      ApiService.currentUserId = 'new-2';
      await ZenoTourStore.markNewAccount('new-2');
      await tester.pumpWidget(app());
      final nav = tester.state<NavigatorState>(find.byType(Navigator).first);
      // Signed up on the way to Sell: Sell opens first.
      nav.pushNamed('/sell');
      await run(tester, const Duration(seconds: 3));
      expect(session.tour.active, isFalse);
      nav.pop();
      await run(tester, const Duration(seconds: 3));
      expect(session.tour.phase, ZenoTourPhase.language);
    });

    testWidgets('the tour opens each screen as Zeno talks about it, then asks what to hunt', (tester) async {
      ApiService.currentUserId = 'u-tour';
      await tester.pumpWidget(app());
      await run(tester, const Duration(milliseconds: 300));
      session.startTour();
      await run(tester, const Duration(seconds: 1));
      expect(find.text('ZENO TOUR · 1 OF 6'), findsOneWidget);
      expect(find.text('Home'), findsWidgets);

      // It moves on by itself once a step has had its time.
      await run(tester, const Duration(seconds: 14), step: const Duration(milliseconds: 200));
      expect(session.tour.index, 1);
      expect(find.byType(ListingSearchScreen), findsOneWidget);

      await tester.tap(find.byKey(const Key('zeno-tour-next')));
      await run(tester, const Duration(seconds: 2));
      expect(find.byType(ZenoScreen), findsOneWidget, reason: 'the Buying Agent');
      expect(find.byType(ListingSearchScreen), findsNothing, reason: 'replaced, not stacked');

      await tester.tap(find.byKey(const Key('zeno-tour-next')));
      await run(tester, const Duration(seconds: 2));
      expect(find.text('route /inbox '), findsOneWidget);

      for (var i = 0; i < 3; i++) {
        await tester.tap(find.byKey(const Key('zeno-tour-next')));
        await run(tester, const Duration(seconds: 2));
      }
      expect(session.tour.phase, ZenoTourPhase.demo);
      expect(find.text('Home'), findsWidgets, reason: 'back on Home for the demo');

      await tester.enterText(find.byKey(const Key('zeno-tour-demo-field')), 'a phone under 20K');
      await tester.testTextInput.receiveAction(TextInputAction.search);
      await run(tester, const Duration(seconds: 3));
      final converse = fakeRequests.where((r) => r.uri.path == '/buy-agent-requests/converse');
      expect((converse.last.json as Map)['message'], 'a phone under 20K');
      expect(session.tour.phase, ZenoTourPhase.finale);

      await tester.tap(find.byKey(const Key('zeno-tour-done')));
      await run(tester, const Duration(seconds: 1));
      expect(session.tour.active, isFalse);
      expect(tester.takeException(), isNull);
    });
  });

  // ── The orb on every screen ────────────────────────────────────────────────

  group("Zeno's orb", () {
    final orb = find.byKey(const Key('zeno-launcher'));
    final selector = find.byKey(const Key('zeno-mode-selector'));

    // 2026-12-11: a tap asks - Voice Mode or Text Mode - instead of opening
    // voice by itself, and the long press to the Zeno tab is gone.
    testWidgets('signed in, it is on the screen, and a tap asks how - opening nothing yet', (tester) async {
      ApiService.currentUserId = 'u1';
      var voices = 0;
      await tester.pumpWidget(app(voice: () {
        voices++;
        return DeepgramSttService(
          microphone: MicrophoneSource(recorder: FakeRecorder()),
          fetchToken: () async => 't',
          connect: (_, __) => FakeSocket(),
        );
      }));
      await run(tester, const Duration(milliseconds: 600));
      expect(orb, findsOneWidget);

      await tester.tap(orb);
      await run(tester, const Duration(milliseconds: 600));
      expect(selector, findsOneWidget);
      expect(find.text('How would you like to use Zeno?'), findsOneWidget);
      expect(find.text('Get help in the way you prefer.'), findsOneWidget);
      expect(find.text('Voice Mode'), findsOneWidget);
      expect(find.text('Speak naturally with Zeno'), findsOneWidget);
      expect(find.text('Text Mode'), findsOneWidget);
      expect(find.text('Type your question or request'), findsOneWidget);
      expect(find.text('Cancel'), findsOneWidget);
      expect(session.isActive, isFalse, reason: 'the tap no longer starts voice');
      expect(voices, 0, reason: 'no speech provider made, so no microphone asked for');
      expect(find.text('Home'), findsOneWidget, reason: 'over the screen, not a route');
      expect(find.textContaining('route /zeno'), findsNothing);
    });

    testWidgets('Voice Mode: the voice session, grown out of the orb, listening', (tester) async {
      ApiService.currentUserId = 'u1';
      final mic = FakeRecorder();
      await tester.pumpWidget(app(
        voice: () => DeepgramSttService(
          microphone: MicrophoneSource(recorder: mic),
          fetchToken: () async => 't',
          connect: (_, __) => FakeSocket(),
        ),
      ));
      await run(tester, const Duration(milliseconds: 600));
      final at = tester.getCenter(orb);
      await tester.tap(orb);
      await run(tester, const Duration(milliseconds: 600));
      await tester.tap(find.byKey(const Key('zeno-mode-voice')));
      await run(tester, const Duration(milliseconds: 900));
      expect(session.isActive, isTrue);
      expect(session.expanded, isTrue);
      expect(session.textMode, isFalse);
      expect(mic.running, isTrue, reason: 'listening');
      expect(selector, findsNothing);
      expect(orb, findsNothing, reason: 'Zeno is open: the orb steps aside');
      // Grown from where the orb was.
      final size = tester.getSize(find.byType(MaterialApp));
      expect(session.origin.x, closeTo(at.dx / size.width * 2 - 1, 0.01));
      expect(session.origin.y, closeTo(at.dy / size.height * 2 - 1, 0.01));
      session.end();
      await letTeardownFinish(tester);
    });

    testWidgets('Text Mode: the panel over this screen - nothing pushed, no microphone', (tester) async {
      ApiService.currentUserId = 'u1';
      var voices = 0;
      await tester.pumpWidget(app(voice: () {
        voices++;
        return DeepgramSttService(
          microphone: MicrophoneSource(recorder: FakeRecorder()),
          fetchToken: () async => 't',
          connect: (_, __) => FakeSocket(),
        );
      }));
      await run(tester, const Duration(milliseconds: 600));
      final nav = tester.state<NavigatorState>(find.byType(Navigator).first);
      final before = session.routes.top;
      await tester.tap(orb);
      await run(tester, const Duration(milliseconds: 600));
      await tester.tap(find.byKey(const Key('zeno-mode-text')));
      await run(tester, const Duration(milliseconds: 600));
      expect(session.chatting, isTrue);
      expect(session.textMode, isTrue);
      expect(find.byKey(const Key('zeno-text-chat')), findsOneWidget);
      expect(find.text('Ask Zeno anything…'), findsOneWidget);
      expect(identical(session.routes.top, before), isTrue, reason: 'no route pushed');
      expect(nav.canPop(), isFalse);
      expect(find.text('Home'), findsOneWidget, reason: 'the screen underneath is still there');
      expect(voices, 0);
      expect(session.voice, isNull, reason: 'Text Mode makes no voice controller at all');
      session.end();
      await run(tester, const Duration(milliseconds: 600));
    });

    // 2026-12-14: over Zeno's negotiation room the orb was a second Zeno,
    // over the first, and sat on the room's Escrow pill.
    testWidgets("not over Zeno's negotiation room - Zeno is the one in it", (tester) async {
      ApiService.currentUserId = 'u1';
      await tester.pumpWidget(app());
      await run(tester, const Duration(milliseconds: 600));
      expect(orb, findsOneWidget);
      final nav = tester.state<NavigatorState>(find.byType(Navigator).first);
      nav.pushNamed('/negotiate');
      await run(tester, const Duration(milliseconds: 600));
      expect(find.text('route /negotiate '), findsOneWidget);
      expect(orb, findsNothing);
      nav.pop();
      await run(tester, const Duration(milliseconds: 600));
      expect(orb, findsOneWidget, reason: 'back on Home, it is back');
    });

    testWidgets('Cancel puts the question away, and so does back - the screen stays', (tester) async {
      ApiService.currentUserId = 'u1';
      await tester.pumpWidget(app());
      final nav = tester.state<NavigatorState>(find.byType(Navigator).first);
      nav.pushNamed('/inbox');
      await run(tester, const Duration(milliseconds: 600));
      await tester.tap(orb);
      await run(tester, const Duration(milliseconds: 600));
      await tester.tap(find.byKey(const Key('zeno-mode-cancel')));
      await run(tester, const Duration(milliseconds: 600));
      expect(selector, findsNothing);
      expect(session.isActive, isFalse);
      expect(orb, findsOneWidget);

      await tester.tap(orb);
      await run(tester, const Duration(milliseconds: 600));
      expect(await tester.binding.handlePopRoute(), isTrue);
      await run(tester, const Duration(milliseconds: 600));
      expect(selector, findsNothing);
      expect(find.text('route /inbox '), findsOneWidget, reason: 'back closed the question, not the inbox');
      expect(session.isActive, isFalse);
    });

    testWidgets('held, it no longer opens the Zeno tab: it says what it is, and a tap does the rest', (tester) async {
      ApiService.currentUserId = 'u1';
      await tester.pumpWidget(app());
      await run(tester, const Duration(milliseconds: 600));
      await tester.longPress(orb);
      await run(tester, const Duration(milliseconds: 600));
      expect(find.textContaining('route /zeno'), findsNothing, reason: 'no hidden way into the Zeno tab');
      expect(find.text('Ask Zeno'), findsOneWidget, reason: 'its tooltip');
      expect(session.isActive, isFalse);
      await run(tester, const Duration(seconds: 2));
      await tester.tap(orb);
      await run(tester, const Duration(milliseconds: 600));
      expect(selector, findsOneWidget);
    });

    testWidgets("the question shows what is left of today's voice", (tester) async {
      ApiService.currentUserId = 'u1';
      setFakeRoute((uri) => uri.path == '/premium/me'
          ? {
              'enabled': true,
              'plan': null,
              'usage': {
                'voice_requests': {
                  'allowance': 10, 'used': 2, 'left': 8, 'per': 'day',
                  'renews_at': DateTime.now().toUtc().add(const Duration(hours: 5)).toIso8601String().replaceAll('Z', ''),
                },
              },
              'trial': {'voice_requests': 8},
            }
          : null);
      await tester.pumpWidget(app());
      await run(tester, const Duration(milliseconds: 600));
      await tester.tap(orb);
      await run(tester, const Duration(milliseconds: 600));
      expect(find.text('8 of 10 left today'), findsOneWidget);
    });

    test('only a daily allowance is said to renew at midnight', () {
      // Seen on a phone, 2026-12-12: an API from before the daily allowance
      // reported a free account's three lifetime tries as used, and the card
      // said "renews at midnight" over them.
      PremiumStatus me(Map<String, dynamic> voice) => PremiumStatus.fromJson({
            'enabled': true,
            'plan': null,
            'usage': {'voice_requests': voice},
          });
      final old = ZenoModeSelector.voiceUsage(me({'allowance': 3, 'used': 3, 'left': 0}))!;
      expect(old.text, 'Free voice requests used');
      expect(old.usedUp, isTrue);
      final daily = ZenoModeSelector.voiceUsage(me({'allowance': 10, 'used': 10, 'left': 0, 'per': 'day'}))!;
      expect(daily.text, 'Used for today · renews at midnight');
      final left = ZenoModeSelector.voiceUsage(me({'allowance': 10, 'used': 3, 'left': 7, 'per': 'day'}))!;
      expect((left.text, left.left, left.allowance), ('7 of 10 left today', 7, 10));
    });

    testWidgets("today's voice used: Voice Mode says when it renews and opens no microphone; Text Mode works",
        (tester) async {
      ApiService.currentUserId = 'u1';
      setFakeRoute((uri) {
        if (uri.path == '/premium/me') {
          return {
            'enabled': true,
            'plan': null,
            'usage': {
              'voice_requests': {
                'allowance': 10, 'used': 10, 'left': 0, 'per': 'day',
                'renews_at': DateTime.now().toUtc().add(const Duration(hours: 5)).toIso8601String().replaceAll('Z', ''),
              },
            },
          };
        }
        if (uri.path == '/zeno/assistant/turn') return {'reply': 'Typed, and answered.', 'action': null};
        return null;
      });
      var voices = 0;
      await tester.pumpWidget(app(voice: () {
        voices++;
        return DeepgramSttService(
          microphone: MicrophoneSource(recorder: FakeRecorder()),
          fetchToken: () async => 't',
          connect: (_, __) => FakeSocket(),
        );
      }));
      await run(tester, const Duration(milliseconds: 600));
      await tester.tap(orb);
      await run(tester, const Duration(milliseconds: 600));
      expect(find.text('Used for today · renews at midnight'), findsOneWidget);
      await tester.tap(find.byKey(const Key('zeno-mode-voice')));
      await run(tester, const Duration(milliseconds: 600));
      expect(find.byKey(const Key('zeno-mode-used-up')), findsOneWidget);
      expect(find.textContaining('voice renews at midnight'), findsOneWidget);
      expect(session.isActive, isFalse);
      expect(voices, 0, reason: 'a microphone that could only be refused is not opened');

      await tester.tap(find.byKey(const Key('zeno-mode-text')));
      await run(tester, const Duration(milliseconds: 600));
      await tester.enterText(find.byKey(const Key('zeno-text-field')), 'a phone under 20K');
      await tester.tap(find.byKey(const Key('zeno-text-send')));
      await run(tester, const Duration(seconds: 3));
      expect(find.text('Typed, and answered.'), findsOneWidget);
      session.end();
      await run(tester, const Duration(milliseconds: 600));
    });

    testWidgets('not when signed out, over sign-in or a call, over a dialog - or switched off', (tester) async {
      await tester.pumpWidget(app());
      await run(tester, const Duration(milliseconds: 600));
      expect(orb, findsNothing, reason: 'signed out');

      ApiService.currentUserId = 'u1';
      final nav = tester.state<NavigatorState>(find.byType(Navigator).first);
      nav.pushNamed('/inbox');
      await run(tester, const Duration(milliseconds: 600));
      expect(orb, findsOneWidget);

      nav.pushNamed('/voip-call');
      await run(tester, const Duration(milliseconds: 600));
      expect(orb, findsNothing, reason: 'in a call');
      nav.pop();
      await run(tester, const Duration(milliseconds: 600));
      expect(orb, findsOneWidget);

      showDialog<void>(context: nav.context, builder: (_) => const AlertDialog(content: Text('Sure?')));
      await run(tester, const Duration(milliseconds: 600));
      expect(orb, findsNothing, reason: 'over a dialog');
      nav.pop();
      await run(tester, const Duration(milliseconds: 600));
      expect(orb, findsOneWidget);

      await ZenoLauncherPrefs.setEnabled(false);
      await run(tester, const Duration(milliseconds: 600));
      expect(orb, findsNothing, reason: 'switched off in Settings');
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool('zeno_launcher_on'), isFalse);
    });

    testWidgets("Settings' switch turns it off, and back on", (tester) async {
      tester.view.physicalSize = const Size(1080, 2400);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(const MaterialApp(home: SettingsScreen(animateBackground: false)));
      await run(tester, const Duration(milliseconds: 300));
      final toggle = find.byKey(const Key('settings-zeno-orb-switch'));
      await tester.scrollUntilVisible(toggle, 200, scrollable: find.byType(Scrollable).first);
      await tester.tap(toggle);
      await run(tester, const Duration(milliseconds: 300));
      expect(ZenoLauncherPrefs.enabled.value, isFalse);
      await tester.tap(toggle);
      await run(tester, const Duration(milliseconds: 300));
      expect(ZenoLauncherPrefs.enabled.value, isTrue);
    });

    testWidgets('dragged across, it stays on the side it was put - and the drag opens nothing', (tester) async {
      ApiService.currentUserId = 'u1';
      await tester.pumpWidget(app());
      await run(tester, const Duration(milliseconds: 600));
      final width = tester.view.physicalSize.width / tester.view.devicePixelRatio;
      expect(tester.getCenter(orb).dx, greaterThan(width / 2));
      await tester.drag(orb, Offset(-width * 0.8, -60));
      await run(tester, const Duration(milliseconds: 800));
      expect(tester.getCenter(orb).dx, lessThan(width / 2));
      expect(selector, findsNothing, reason: 'moving it is not asking it anything');
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool('zeno_launcher_left'), isTrue);
    });
  });

  // ── Text Mode (2026-12-11) ────────────────────────────────────────────────

  group('Text Mode', () {
    final panel = find.byKey(const Key('zeno-text-chat'));
    final field = find.byKey(const Key('zeno-text-field'));

    Future<void> openText(WidgetTester tester) async {
      await tester.tap(find.byKey(const Key('zeno-launcher')));
      await run(tester, const Duration(milliseconds: 600));
      await tester.tap(find.byKey(const Key('zeno-mode-text')));
      await run(tester, const Duration(milliseconds: 600));
    }

    Future<void> type(WidgetTester tester, String text, {Duration then = const Duration(seconds: 3)}) async {
      await tester.enterText(field, text);
      await tester.pump();
      await tester.tap(find.byKey(const Key('zeno-text-send')));
      await run(tester, then);
    }

    List<Map> turns() => [
          for (final r in fakeRequests)
            if (r.uri.path == '/zeno/assistant/turn') r.json as Map,
        ];

    testWidgets('no microphone: no permission asked for, no speech connection opened', (tester) async {
      ApiService.currentUserId = 'u1';
      setFakeRoute((uri) => uri.path == '/zeno/assistant/turn' ? {'reply': 'Hi! How can I help?', 'action': null} : null);
      final mic = _CountingRecorder();
      var connections = 0;
      var voices = 0;
      await tester.pumpWidget(app(voice: () {
        voices++;
        return DeepgramSttService(
          microphone: MicrophoneSource(recorder: mic),
          fetchToken: () async => 't',
          connect: (_, __) {
            connections++;
            return FakeSocket();
          },
        );
      }));
      await run(tester, const Duration(milliseconds: 600));
      await openText(tester);
      await type(tester, 'hello zeno');
      expect(find.text('Hi! How can I help?'), findsOneWidget);
      expect(voices, 0, reason: 'no speech provider is made for Text Mode');
      expect(mic.permissionAsks, 0, reason: 'so the microphone permission is never asked for');
      expect(mic.startCount, 0);
      expect(connections, 0);
      expect(session.voice, isNull);
      session.end();
      await run(tester, const Duration(milliseconds: 600));
    });

    testWidgets("a typed turn is the assistant's own: POST /zeno/assistant/turn, as text, in its conversation",
        (tester) async {
      ApiService.currentUserId = 'u1';
      setFakeRoute((uri) => uri.path == '/zeno/assistant/turn'
          ? {'reply': 'About 850K to 950K.', 'action': null, 'suggestions': ['Find me one', 'Is that fair?']}
          : null);
      await tester.pumpWidget(app());
      await run(tester, const Duration(milliseconds: 600));
      await openText(tester);
      await type(tester, "what's a fair price for a 2014 axio");
      final body = turns().single;
      expect(body['message'], "what's a fair price for a 2014 axio");
      expect(body['mode'], 'text', reason: 'never one of the day\'s voice requests');
      expect(body['conversation_mode'], 'assistant');
      expect(find.text('About 850K to 950K.'), findsOneWidget, reason: "Zeno's answer, over the bar");
      // Zeno's replies to tap, sent as if typed.
      await tester.tap(find.text('Find me one'));
      await run(tester, const Duration(seconds: 3));
      expect(turns().last['message'], 'Find me one');
      expect((turns().last['history'] as List).map((h) => (h as Map)['content']),
          containsAll(["what's a fair price for a 2014 axio", 'About 850K to 950K.']));
      session.end();
      await run(tester, const Duration(milliseconds: 600));
    });

    testWidgets('the saved conversation is picked up, and what is said is saved with it', (tester) async {
      ApiService.currentUserId = 'u1';
      await ZenoChatStore.save(
        'assistant',
        ZenoConversation(
          turns: const [
            ZenoStoredTurn(role: 'user', content: 'show me sofas'),
            ZenoStoredTurn(role: 'broker', content: 'Here are some sofas near you.'),
          ],
          history: const [
            {'role': 'user', 'content': 'show me sofas'},
            {'role': 'assistant', 'content': 'Here are some sofas near you.'},
          ],
          savedAt: DateTime.now().toUtc(),
        ),
      );
      setFakeRoute((uri) => uri.path == '/zeno/assistant/turn' ? {'reply': 'A grey one, then.', 'action': null} : null);
      await tester.pumpWidget(app());
      await run(tester, const Duration(milliseconds: 600));
      await openText(tester);
      // A bar, not a second Zeno tab: the old conversation is not read back
      // on screen - Zeno says hello - but it is the one carried on.
      expect(find.text('Here are some sofas near you.'), findsNothing);
      expect(find.byKey(const Key('zeno-text-reply')), findsOneWidget);
      await type(tester, 'something grey');
      expect((turns().single['history'] as List).map((h) => (h as Map)['content']),
          containsAll(['show me sofas', 'Here are some sofas near you.']),
          reason: 'the same conversation, carried on');
      session.end();
      await run(tester, const Duration(milliseconds: 600));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
      final saved = await tester.runAsync(() => ZenoChatStore.load('assistant'));
      expect(saved!.turns.map((t) => t.content),
          containsAllInOrder(['show me sofas', 'Here are some sofas near you.', 'something grey', 'A grey one, then.']));
    });

    testWidgets('over a screen and closed, the screen underneath is exactly where it was', (tester) async {
      ApiService.currentUserId = 'u1';
      setFakeRoute((uri) => uri.path == '/zeno/assistant/turn' ? {'reply': 'Sure thing.', 'action': null} : null);
      final scroll = ScrollController();
      addTearDown(scroll.dispose);
      _Feed.builds = 0;
      await tester.pumpWidget(app(home: _Feed(controller: scroll)));
      await run(tester, const Duration(milliseconds: 600));
      scroll.jumpTo(1200);
      await run(tester, const Duration(milliseconds: 100));

      await openText(tester);
      await type(tester, 'hi');
      expect(panel, findsOneWidget);
      expect(find.text('Sure thing.'), findsOneWidget);
      // Nothing dims or covers the screen: a drag on it scrolls it.
      await tester.drag(find.text('Item 20'), const Offset(0, -200));
      await run(tester, const Duration(milliseconds: 600));
      expect(scroll.offset, greaterThan(1200), reason: 'the screen behind the bar is the screen');
      scroll.jumpTo(1200);
      await run(tester, const Duration(milliseconds: 100));
      expect(session.textMode, isTrue, reason: 'and Text Mode is still there');
      // Zeno's answer can be put away until it says something new.
      await tester.tap(find.byKey(const Key('zeno-text-hide')));
      await run(tester, const Duration(milliseconds: 600));
      expect(find.text('Sure thing.'), findsNothing);
      await tester.tap(find.byKey(const Key('zeno-text-close')));
      await run(tester, const Duration(milliseconds: 600));
      expect(session.isActive, isFalse);
      expect(panel, findsNothing);
      expect(scroll.offset, 1200);
      expect(_Feed.builds, 1, reason: 'the screen was never rebuilt from scratch');
      expect(find.text('Item 20'), findsOneWidget, reason: 'and shows what it showed');
    });

    testWidgets('back is the screen\'s: it goes back, and Text Mode stays with the user', (tester) async {
      ApiService.currentUserId = 'u1';
      await tester.pumpWidget(app());
      tester.state<NavigatorState>(find.byType(Navigator).first).pushNamed('/inbox');
      await run(tester, const Duration(milliseconds: 600));
      await openText(tester);
      expect(await tester.binding.handlePopRoute(), isTrue);
      await run(tester, const Duration(milliseconds: 600));
      expect(find.text('route /inbox '), findsNothing, reason: 'back from the inbox, as without Zeno');
      expect(panel, findsOneWidget);
      expect(session.textMode, isTrue);
      session.end();
      await run(tester, const Duration(milliseconds: 600));
    });

    testWidgets('Zeno opening a screen leaves the bar, and puts the keyboard away', (tester) async {
      ApiService.currentUserId = 'u1';
      setFakeRoute((uri) => uri.path == '/zeno/assistant/turn'
          ? {'reply': 'Opening your inbox.', 'action': {'type': 'NAVIGATE', 'destination': 'inbox'}}
          : null);
      await tester.pumpWidget(app());
      await run(tester, const Duration(milliseconds: 600));
      await openText(tester);
      expect(tester.widget<TextField>(field).focusNode!.hasFocus, isTrue, reason: 'opened to type in');
      await type(tester, 'open my inbox');
      expect(find.text('route /inbox '), findsOneWidget, reason: 'through the action runner');
      expect(session.docked && session.textMode, isTrue);
      expect(panel, findsOneWidget);
      expect(tester.widget<TextField>(field).focusNode!.hasFocus, isFalse, reason: 'the inbox can be seen');
      // The answer steps aside so the inbox can be seen (2026-12-14), and is
      // a tap away.
      expect(find.text('Opening your inbox.'), findsNothing);
      await tester.tap(find.byKey(const Key('zeno-text-show-conversation')));
      await run(tester, const Duration(milliseconds: 500));
      expect(find.text('Opening your inbox.'), findsOneWidget, reason: 'what Zeno did, in the conversation');
      // A tap on the field is back to typing.
      await tester.tap(field);
      await run(tester, const Duration(milliseconds: 400));
      expect(session.chatting, isTrue);
      session.end();
      await run(tester, const Duration(milliseconds: 600));
    });

    testWidgets('its microphone button is voice mode, asked for by a tap', (tester) async {
      ApiService.currentUserId = 'u1';
      final mic = FakeRecorder();
      await tester.pumpWidget(app(voice: () => DeepgramSttService(
            microphone: MicrophoneSource(recorder: mic),
            fetchToken: () async => 't',
            connect: (_, __) => FakeSocket(),
          )));
      await run(tester, const Duration(milliseconds: 600));
      await openText(tester);
      expect(mic.startCount, 0);
      await tester.tap(find.byKey(const Key('zeno-text-mic')));
      await run(tester, const Duration(milliseconds: 900));
      expect(session.expanded, isTrue);
      expect(session.textMode, isFalse);
      expect(mic.running, isTrue);
      session.end();
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 200)));
      await run(tester, const Duration(milliseconds: 600));
    });

    testWidgets('a call waits for its Call button in the panel, as everywhere', (tester) async {
      ApiService.currentUserId = 'u1';
      setFakeRoute((uri) {
        if (uri.path == '/zeno/assistant/turn') {
          return {
            'reply': 'Calling Jane - just confirm.',
            'action': {
              'type': 'CALL', 'contact': 'jane', 'call_type': 'audio', 'requires_confirmation': true,
              'target': {
                'listing_id': 'listing-9', 'listing_name': 'Toyota Axio 2014', 'peer_id': 'seller-9',
                'peer_name': 'Jane Wanjiru', 'role': 'buyer', 'buyer_id': 'me',
              },
            },
          };
        }
        if (uri.path == '/calls/initiate') return {'room_id': 'room-1', 'call_token': 'call-tok'};
        return null;
      });
      await tester.pumpWidget(app());
      await run(tester, const Duration(milliseconds: 600));
      await openText(tester);
      await type(tester, 'call jane', then: const Duration(seconds: 5));
      expect(find.text('Call Jane Wanjiru?'), findsOneWidget);
      expect(fakeRequests.where((r) => r.uri.path == '/calls/initiate'), isEmpty, reason: 'no call without a tap');
      await tester.tap(find.text('Call'));
      await run(tester, const Duration(seconds: 1));
      expect(fakeRequests.where((r) => r.uri.path == '/calls/initiate'), hasLength(1));
      expect(find.textContaining('route /voip-call'), findsOneWidget);
      expect(session.isActive, isFalse);
    });

    testWidgets("today's voice used mid-conversation: it says when it renews, and Text Mode carries on", (tester) async {
      ApiService.currentUserId = 'u1';
      var turn = 0;
      setFakeRoute((uri) {
        if (uri.path != '/zeno/assistant/turn') return null;
        turn++;
        // The spoken turn is refused for the day's voice; the typed one
        // after it is answered - typing is never counted.
        return turn == 1
            ? const FakeResponse({
                'detail': {
                  'code': 'ALLOWANCE_USED', 'feature': 'voice_requests', 'plan': null, 'upgrade_to': 'plus',
                  'message': "You've used today's 10 free voice requests. They renew at midnight, and typing "
                      'to Zeno stays free until then - or BROKA Plus gives you 15 a day, from KES 199.',
                },
              }, statusCode: 402)
            : {'reply': 'Here are phones under 20K.', 'action': null};
      });
      late FakeSocket socket;
      final mic = FakeRecorder();
      await tester.pumpWidget(app(voice: () => DeepgramSttService(
            microphone: MicrophoneSource(recorder: mic),
            fetchToken: () async => 't',
            connect: (_, __) => socket = FakeSocket(),
          )));
      await run(tester, const Duration(milliseconds: 600));
      await tester.tap(find.byKey(const Key('zeno-launcher')));
      await run(tester, const Duration(milliseconds: 600));
      await tester.tap(find.byKey(const Key('zeno-mode-voice')));
      await run(tester, const Duration(milliseconds: 900));
      socket.emit(deepgramResults('find me a phone under 20K', isFinal: true, speechFinal: true));
      await run(tester, const Duration(seconds: 2));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 200)));
      await run(tester, const Duration(milliseconds: 600));

      expect(find.textContaining('They renew at midnight'), findsOneWidget);
      expect(find.text('Voice renews at midnight'), findsOneWidget);
      expect(mic.running, isFalse, reason: 'every further sentence would be refused');
      expect(session.expanded, isTrue, reason: 'the full view stays to say so');
      expect(tester.widget<Opacity>(find.descendant(
              of: find.byKey(const Key('zeno-voice-pause')), matching: find.byType(Opacity)).first).opacity,
          lessThan(1), reason: 'Resume rests until midnight');
      expect(find.text('Resume'), findsOneWidget);

      await tester.tap(find.byKey(const Key('zeno-voice-text-mode')));
      await run(tester, const Duration(seconds: 1));
      expect(session.chatting && session.textMode, isTrue);
      expect(tester.widget<TextField>(field).controller!.text, 'find me a phone under 20K',
          reason: 'what was said is ready to send, not to be said again');
      await tester.tap(find.byKey(const Key('zeno-text-send')));
      await run(tester, const Duration(seconds: 3));
      expect(turns().last['mode'], 'text');
      expect(turns().last['message'], 'find me a phone under 20K');
      expect(find.text('Here are phones under 20K.'), findsOneWidget);
      expect(mic.startCount, 1, reason: 'no microphone opened for the typed turn');
      session.end();
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 200)));
      await run(tester, const Duration(milliseconds: 600));
    });

    testWidgets('stepping out of the app leaves Text Mode as it was - it has no microphone to stop', (tester) async {
      addTearDown(() => tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed));
      ApiService.currentUserId = 'u1';
      await tester.pumpWidget(app());
      await run(tester, const Duration(milliseconds: 600));
      await openText(tester);
      await tester.enterText(field, 'the seller said 0712');
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await run(tester, const Duration(milliseconds: 300));
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await run(tester, const Duration(milliseconds: 300));
      expect(session.chatting, isTrue);
      expect(tester.widget<TextField>(field).controller!.text, 'the seller said 0712', reason: 'nothing typed is lost');
      session.end();
      await run(tester, const Duration(milliseconds: 600));
    });

    testWidgets("a reply that never came: Try again sends it once more", (tester) async {
      ApiService.currentUserId = 'u1';
      var attempt = 0;
      setFakeRoute((uri) {
        if (uri.path != '/zeno/assistant/turn') return null;
        attempt++;
        return attempt == 1 ? const FakeResponse.error() : {'reply': 'There you are.', 'action': null};
      });
      await tester.pumpWidget(app());
      await run(tester, const Duration(milliseconds: 600));
      await openText(tester);
      await type(tester, 'hello?');
      expect(find.textContaining("couldn't reach Zeno"), findsOneWidget);
      await tester.tap(find.byKey(const Key('zeno-text-retry')));
      await run(tester, const Duration(seconds: 3));
      expect(find.text('There you are.'), findsOneWidget);
      expect(turns().map((t) => t['message']), ['hello?', 'hello?'], reason: 'sent once more, once');
      expect(find.textContaining("couldn't reach Zeno"), findsNothing);
      session.end();
      await run(tester, const Duration(milliseconds: 600));
    });

    testWidgets('fits a 320dp phone at 1.3x text, keyboard up', (tester) async {
      tester.view.physicalSize = const Size(320, 568);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      ApiService.currentUserId = 'u1';
      setFakeRoute((uri) => uri.path == '/zeno/assistant/turn'
          ? {'reply': 'Here is a long answer, the kind that wraps over several lines of a narrow phone.', 'action': null}
          : null);
      // The keyboard up: 260 of the 568 points.
      await tester.pumpWidget(MediaQuery(
        data: const MediaQueryData(
            size: Size(320, 568), textScaler: TextScaler.linear(1.3), viewInsets: EdgeInsets.only(bottom: 260)),
        child: app(),
      ));
      await run(tester, const Duration(milliseconds: 600));
      session.startText();
      await run(tester, const Duration(milliseconds: 600));
      await type(tester, 'a question');
      expect(tester.takeException(), isNull);
      final composer = tester.getRect(field);
      expect(composer.bottom, lessThanOrEqualTo(568 - 260), reason: 'the composer sits above the keyboard');
      session.end();
      await run(tester, const Duration(milliseconds: 600));
    });

    for (final (name, size) in const [('a phone', Size(393, 873)), ('a tablet', Size(800, 1280))]) {
      testWidgets('on $name the bar floats above the bottom navigation, at a phone-like width', (tester) async {
        tester.view.physicalSize = size * 2;
        tester.view.devicePixelRatio = 2.0;
        addTearDown(tester.view.reset);
        ApiService.currentUserId = 'u1';
        await tester.pumpWidget(app());
        await run(tester, const Duration(milliseconds: 600));
        session.startText();
        await run(tester, const Duration(milliseconds: 600));
        final rect = tester.getRect(panel);
        expect(rect.width, lessThanOrEqualTo(ZenoTextChat.maxWidth));
        expect(rect.center.dx, closeTo(size.width / 2, 1), reason: 'centred');
        final lift = (size.height * ZenoTextChat.lift).clamp(ZenoTextChat.minLift, ZenoTextChat.maxLift);
        expect(rect.bottom, closeTo(size.height - ZenoTextChat.navigation - lift, 1),
            reason: 'clear of the navigation bar, not sitting on it');
        expect(rect.height, lessThan(90), reason: 'a bar, not a panel');
        session.end();
        await run(tester, const Duration(milliseconds: 600));
      });
    }
  });
}

/// A recorder that counts the permission prompts it would have shown.
class _CountingRecorder extends FakeRecorder {
  int permissionAsks = 0;

  @override
  Future<bool> hasPermission({bool request = true}) async {
    permissionAsks++;
    return super.hasPermission(request: request);
  }
}

/// A long list, scrolled: the screen Text Mode must leave where it was.
class _Feed extends StatefulWidget {
  const _Feed({required this.controller});

  final ScrollController controller;
  static int builds = 0;

  @override
  State<_Feed> createState() => _FeedState();
}

class _FeedState extends State<_Feed> {
  @override
  void initState() {
    super.initState();
    _Feed.builds++;
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        body: ListView.builder(
          controller: widget.controller,
          itemCount: 200,
          itemExtent: 60,
          itemBuilder: (_, i) => Text('Item $i'),
        ),
      );
}
