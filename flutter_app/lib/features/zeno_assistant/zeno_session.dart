// Zeno, staying with the user from screen to screen.
//
// Voice mode used to belong to the Zeno tab. "Open my dashboard" opened the
// dashboard and, because the microphone must not outlive the screen that
// opened it, ended the conversation: on the dashboard, Zeno was gone, and
// "now search for a PS5" meant going back to the Zeno tab to ask again. A
// phone's assistant doesn't work like that - it opens the app and is still
// there.
//
// So the conversation lives here, above the Navigator (ZenoSessionHost in
// MaterialApp.builder), not in any one screen:
//
//   expanded   the full-screen voice view (zeno_live_overlay.dart);
//   docked     a pill over whatever screen is showing, still listening -
//              what opening a screen does to it;
//   chat       Text Mode over the screen in front, ready to type
//              (zeno_text_chat.dart: a floating bar since 2026-12-12);
//   closed     nothing listening, nothing on screen.
//
// Text Mode (2026-12-11) is the same session without a microphone: the
// floating orb offers Voice Mode or Text Mode (zeno_launcher.dart), and
// startText() opens the panel with no voice controller made, no permission
// asked for and no speech provider connected. Its turns are the same turns
// (send), with the same actions and safeguards, and Zeno opening a screen
// docks it ([docked] and [textMode]): the bar stays, the keyboard goes. Voice mode's keyboard comes here too
// (switchToText): the microphone stops first, and the conversation goes on
// in the panel. [lines] is the conversation as the panel shows it.
//
// Its turns are the Zeno tab's conversation: while the tab is open
// (ZenoSessionChat) they appear there as they happen, and otherwise they
// are added to the saved conversation (ZenoChatStore) to be there when it
// opens.
//
// Where the microphone goes matters more now that it outlives screens:
//   - one voice session at a time (ZenoVoiceController's arbiter): the
//     negotiation room's voice card or a voice note takes it, and Zeno's
//     pill shows it has stopped listening rather than listen deaf;
//   - a call ends the session before it rings (the call needs the
//     microphone), and so does signing out;
//   - the app leaving the foreground ends it (ZenoSessionHost): nothing
//     listens from the background;
//   - a silence is not the end of the conversation (2026-10-09). The
//     microphone used to stop after a minute with nothing said, without a
//     word: the voice view folded away and whatever the user said next was
//     never heard. Now Zeno checks in - "are you still there?", in a few
//     different ways (zeno_check_ins.dart) - and only after two of those,
//     says it is stepping back and stops the microphone (the speech
//     provider bills by the minute, whether anyone is talking or not). The
//     pill then says "Tap to talk".
//
// Words said while Zeno is still working out its last answer are kept and
// sent after it, not dropped (they used to be: send() returned early).
//
// It also runs Zeno's tour of BROKA (zeno_tour.dart) - and Zeno's
// introduction, the conversation a new account is offered the first time
// Home is in front (zeno_intro.dart) - and tells the floating orb
// (zeno_launcher.dart) which screen is showing.
import 'dart:async';
import 'dart:collection';

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/widgets.dart';
import 'package:flutter/scheduler.dart';

import '../../core/utils/result.dart';
import '../../services/api_service.dart';
import '../../services/broka_tts.dart';
import '../../services/realtime_stt.dart';
import '../../services/zeno_chat_store.dart';
import '../../services/zeno_voice_controller.dart';
import 'data/zeno_assistant_repository.dart';
import 'domain/zeno_action.dart';
import 'presentation/zeno_action_card.dart' show ZenoActionPhase;
import 'zeno_action_runner.dart';
import 'zeno_check_ins.dart';
import 'zeno_screen_help.dart';
import 'zeno_tour.dart';
import 'zeno_voice_sound.dart';

enum ZenoSessionView { closed, expanded, docked, chat }

/// One message of the conversation, as Text Mode's panel shows it.
@immutable
class ZenoChatLine {
  const ZenoChatLine({
    required this.id,
    required this.fromZeno,
    required this.text,
    this.retry,
    this.live = false,
  });

  /// Goes up with each line, for the panel to tell a new one from one it
  /// has already shown.
  final int id;
  final bool fromZeno;
  final String text;

  /// On a reply that never came: what to send again.
  final String? retry;

  /// Said in this session, rather than read back from the saved
  /// conversation: only these are written out word by word as they arrive.
  final bool live;
}

/// The Zeno tab's conversation, as the session sees it while the tab is
/// open.
abstract interface class ZenoSessionChat {
  /// Whether the chat is the screen in front.
  bool get isFrontmost;

  /// The conversation so far, newest last, for the next turn's context.
  List<Map<String, String>> recentHistory(int count);

  /// The user said [text] to the session.
  void sessionHeard(String text);

  /// Zeno answered it - with, sometimes, replies to tap and a link
  /// (the escrow walkthrough's).
  void sessionAnswered(String reply, ZenoAction? action,
      {List<String> suggestions = const [], ZenoLink? link});

  /// No answer came.
  void sessionFailed(String text);

  /// Back to typing, in the chat.
  void focusComposer();
}

/// Which screen is on top, and what was just opened. The session needs a
/// NavigatorState to act on and has no route context to find one from;
/// this observer is attached to the app's Navigator and hands it over.
class ZenoRouteWatch extends NavigatorObserver {
  ZenoRouteWatch(this._onPush, [this._onTop]);

  final void Function(Route<dynamic> route) _onPush;

  /// The screen in front changed, any way at all.
  final VoidCallback? _onTop;

  Route<dynamic>? top;

  /// The Navigator's routes as this observer has seen them, bottom first -
  /// for [page]: what is under a dialog is only known by keeping the stack.
  final List<Route<dynamic>> _stack = [];

  /// The page in front: the top route that is a whole screen - not a
  /// dialog, a sheet or a menu over it (2026-12-13). A dialog over Home is
  /// still Home to Zeno.
  Route<dynamic>? get page {
    for (var i = _stack.length - 1; i >= 0; i--) {
      if (_stack[i] is PageRoute) return _stack[i];
    }
    return null;
  }

  /// What Zeno knows of the page in front - read when it is asked for, so
  /// it is never a copy that has gone stale.
  ZenoScreenContext? get screenContext => ZenoScreenContext.of(page);

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    top = route;
    _stack.add(route);
    _onPush(route);
    _onTop?.call();
  }

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) {
    if (identical(route, top)) top = previousRoute;
    _stack.remove(route);
    _onTop?.call();
  }

  @override
  void didRemove(Route<dynamic> route, Route<dynamic>? previousRoute) {
    if (identical(route, top)) top = previousRoute;
    _stack.remove(route);
    _onTop?.call();
  }

  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) {
    if (identical(oldRoute, top)) top = newRoute;
    final i = oldRoute == null ? -1 : _stack.indexOf(oldRoute);
    if (newRoute != null) {
      if (i < 0) {
        _stack.add(newRoute);
      } else {
        _stack[i] = newRoute;
      }
    } else if (i >= 0) {
      _stack.removeAt(i);
    }
    if (newRoute != null) _onPush(newRoute);
    _onTop?.call();
  }
}

/// The screens Zeno knows how to help with, by what they are for
/// (2026-12-13). Only these two for now; every other screen is none - Zeno
/// is the general assistant there, as before.
///
/// Sent with each turn as `screen_context` ([wire]), so Zeno's answers know
/// where the user is, and used to pick what Zeno offers first. A hint about
/// where the user is - never part of the conversation, never a message.
enum ZenoScreenContext {
  /// Home: browsing the marketplace.
  home('home', '/home'),

  /// The independent escrow services (safe_payment/escrow_services_screen.dart).
  escrowServices('escrow_services', '/escrow-services');

  const ZenoScreenContext(this.wire, this.routeName);

  /// What the server accepts (backend zeno_assistant/router.py).
  final String wire;

  /// The route that is this screen. By name, never by position: the first
  /// route is not necessarily Home.
  final String routeName;

  static ZenoScreenContext? of(Route<dynamic>? route) {
    final name = route?.settings.name;
    for (final c in values) {
      if (c.routeName == name) return c;
    }
    return null;
  }
}

class ZenoSession extends ChangeNotifier implements ZenoTourHost {
  ZenoSession({
    ZenoAssistantRepository? repository,
    BrokaTts? tts,
    ZenoCheckIns? checkIns,
    @visibleForTesting this.voiceService,
  })  : _repository = repository ?? zenoAssistantRepository,
        _tts = tts ?? BrokaTts.instance,
        _checkIns = checkIns ?? ZenoCheckIns() {
    routes = ZenoRouteWatch(_onRoutePushed, _onTopChanged);
    // Long before voice mode is first opened: whether the user muted Zeno.
    unawaited(ZenoVoiceSound.load());
  }

  /// Attach to the app's Navigator (MaterialApp.navigatorObservers).
  late final ZenoRouteWatch routes;

  /// The speech provider for a session started without one (the floating
  /// orb's). Tests pass a fake; the app leaves it null for the real one.
  final RealtimeSttProvider Function()? voiceService;

  /// Zeno showing the user around (zeno_tour.dart).
  late final ZenoTour tour = ZenoTour(this,
      // The guide's language becomes Zeno's (Settings shows and changes it).
      onLanguage: (language) => unawaited(ApiService.setLanguage(language)));

  /// Goes up each time the screen in front changes - for what is drawn
  /// over it (the floating orb), told after the frame that changed it.
  final ValueNotifier<int> screenChanged = ValueNotifier(0);

  /// The page in front, as far as Zeno knows how to help with it
  /// (ZenoScreenContext) - read from the Navigator each time, so a turn
  /// sent after the user moved on says where they are now.
  ZenoScreenContext? get screenContext => routes.screenContext;

  /// [screenContext] when the listeners were last told of it.
  ZenoScreenContext? _shownContext;

  /// Zeno's opening line this session, until the user answers it - while
  /// it is unanswered, Text Mode's follows the page (see _greet).
  ZenoChatLine? _opener;
  ZenoScreenContext? _openerFor;

  final ZenoAssistantRepository _repository;
  final BrokaTts _tts;
  final ZenoCheckIns _checkIns;

  /// Where voice mode grows from when the Zeno tab's microphone opens it.
  static const fromMic = Alignment(0.82, 0.9);

  // A silence, and what Zeno does about it - see the header. Full screen,
  // the user is talking to Zeno and a pause is a pause: it checks in,
  // asks again, then rests. Docked over a screen it opened, the user is
  // reading, not ignoring it: once, later, then it rests.
  static const checkInAfter = Duration(seconds: 14);
  static const checkInAgainAfter = Duration(seconds: 18);
  static const restAfter = Duration(seconds: 16);
  static const browsingCheckInAfter = Duration(seconds: 45);
  static const browsingRestAfter = Duration(seconds: 40);

  /// Screens the tour is never offered over: Home is the first route,
  /// and these can be first too.
  static const _noTourOn = {'/splash', '/auth', '/voip-call'};

  /// Routes the session must not survive: a call needs the microphone,
  /// and signing out or starting over ends the account's conversation.
  static const _endsOn = {'/voip-call', '/auth', '/splash'};

  static ZenoSession? maybeOf(BuildContext context) =>
      context.getInheritedWidgetOfExactType<ZenoSessionScope>()?.session;

  ZenoSessionView _view = ZenoSessionView.closed;
  ZenoVoiceController? _voice;
  ZenoSessionChat? _chat;

  /// The context sent with each turn when the chat isn't open to ask.
  final List<Map<String, String>> _history = [];
  Future<void>? _seeding;
  Future<void> _storeWrites = Future.value();
  Future<void>? _closing;

  // Bumped by start() and end(): a reply for a session that has ended is
  // recorded, but not spoken or acted on.
  int _epoch = 0;

  String? _heard;
  String? _reply;
  bool _thinking = false;
  ZenoAction? _action;
  ZenoActionPhase? _phase;
  int _burst = 0;
  // Zeno's voice in voice mode: on unless the user turned it off
  // (zeno_voice_sound.dart, 2026-12-13). It was silent until asked from
  // 2026-10-25; asked for from a phone, voice mode speaks again.
  bool _muted = !ZenoVoiceSound.on.value;
  bool _typing = false;

  /// Voice mode's Pause: the microphone is off and Zeno is quiet, and the
  /// full-screen view stays up to be resumed from. Without this flag a
  /// closed microphone under the expanded view is what _onVoice docks into
  /// the pill ("Tap to talk") - the right thing when Zeno stepped back after
  /// a silence, the wrong one when the user asked for a pause.
  bool _paused = false;

  /// Text Mode: the session is typed, in the panel or in its pill, and
  /// owns no microphone.
  bool _textMode = false;

  /// The day's voice requests are used (a 402 for voice_requests): voice
  /// mode says when they renew and offers Text Mode, and the microphone
  /// stays shut - every further sentence would be refused the same way.
  bool _voiceUsedUp = false;

  /// What was said when voice was refused, for Text Mode's composer.
  String? _draft;

  /// The conversation for the panel, newest last: what was saved, then
  /// this session's turns. Seeded at the start like [_history], and
  /// [_restoring] until it is.
  final List<ZenoChatLine> _lines = [];
  int _lineId = 0;
  bool _restoring = false;

  /// What the newest reply offers to tap: replies to send, and a link (the
  /// escrow walkthrough's).
  List<String> _suggestions = const [];
  ZenoLink? _link;
  bool _pillAtTop = false;
  bool _guideFolded = false;
  final Set<int> _guideVisited = {};
  Alignment _origin = fromMic;
  bool _speakingSelf = false;
  bool _wasListening = false;

  /// Check-ins since the user last said anything. See _onQuiet.
  int _nudges = 0;

  /// Zeno's last real answer this session (not a check-in), for what a
  /// check-in follows.
  String? _answered;

  /// Said while Zeno was still answering: sent next.
  String? _queued;
  Timer? _queueTimer;

  bool _tourOfferScheduled = false;
  Timer? _tourOffer;
  bool _screenNotifyScheduled = false;
  bool _disposed = false;

  /// The screen Zeno opened last. When it is still the one in front, the
  /// next screen Zeno opens replaces it - see ZenoActionRunner.runOn.
  Route<dynamic>? _opened;

  Timer? _beat;
  Timer? _quiet;
  Timer? _speakCap;

  /// A reply's words wait for its voice (2026-10-12). The text went up the
  /// moment it arrived and the audio seconds later, once fetched, so the
  /// captions had moved on while Zeno was still saying something else - or
  /// read ahead of it. Now, in voice mode with sound on, the reply shows as
  /// it starts playing (orb still "thinking" until then), or after
  /// [_holdLimit] or a voice failure, so the words never wait for long.
  bool _holdReply = false;
  Timer? _holdCap;
  static const _holdLimit = Duration(milliseconds: 3500);

  /// The line's words went up before its voice began: the voice took longer
  /// than [_holdLimit], failed, or was cut off - or there was none to wait
  /// for. The captions then show it whole and keep it so (2026-12-14):
  /// following the voice once it did start wiped the words and wrote them
  /// out again, and the same reply read as said twice.
  bool _shownWhole = false;

  bool _shouldHold(String text) => !_muted && text.isNotEmpty && (_voice?.isOpen ?? false);

  /// [text] is going up as Zeno's line: held for its voice when it will be
  /// [spoken] and there is a voice to wait for, else shown whole at once.
  void _holdFor(String text, {bool spoken = true}) {
    _holdReply = spoken && _shouldHold(text);
    _shownWhole = !_holdReply;
  }

  /// The held line goes up - [spoken] when its voice has started, and the
  /// captions follow it from the first word.
  void _releaseReply({bool spoken = false}) {
    _holdCap?.cancel();
    if (!_holdReply) return;
    _holdReply = false;
    _shownWhole = !spoken;
    notifyListeners();
  }

  ZenoSessionView get view => _view;
  bool get isActive => _view != ZenoSessionView.closed;
  bool get expanded => _view == ZenoSessionView.expanded;
  bool get docked => _view == ZenoSessionView.docked;

  /// Text Mode's panel is on screen.
  bool get chatting => _view == ZenoSessionView.chat;

  /// The session is typed - its panel open or minimised to the pill.
  bool get textMode => _textMode && isActive;

  /// See [_voiceUsedUp].
  bool get voiceUsedUp => _voiceUsedUp;

  /// The conversation as Text Mode's panel shows it, newest last.
  List<ZenoChatLine> get lines => UnmodifiableListView(_lines);

  /// The saved conversation is still being read back.
  bool get restoring => _restoring;
  List<String> get suggestions => _suggestions;
  ZenoLink? get link => _link;

  /// What was said when voice was refused, once: Text Mode's composer
  /// starts with it, so nothing has to be said twice.
  String? takeDraft() {
    final d = _draft;
    _draft = null;
    return d;
  }
  ZenoVoiceController? get voice => _voice;
  bool get listening => _voice?.isOpen ?? false;
  String? get heard => _heard;
  String? get reply => _holdReply ? null : _reply;
  bool get thinking => _thinking || _holdReply;
  ZenoAction? get action => _action;
  ZenoActionPhase? get phase => _phase;
  int get burst => _burst;
  bool get muted => _muted;
  bool get paused => _paused;
  bool get typing => _typing;

  /// How far through its spoken reply Zeno's voice is (BrokaTts), for the
  /// voice view's captions to follow; null when there is no audio to follow,
  /// or when the reply is already up whole ([_shownWhole]) - the words on
  /// screen are never taken away to be written out again.
  ValueListenable<double?>? get captionProgress => _shownWhole ? null : _tts.captionProgress;
  bool get pillAtTop => _pillAtTop;
  bool get guideFolded => _guideFolded;
  Set<int> get guideVisited => Set.unmodifiable(_guideVisited);
  Alignment get origin => _origin;

  /// Where the pill is, for the voice view to shrink into and grow from.
  Alignment get dockOrigin => Alignment(0, _pillAtTop ? -0.86 : 0.84);

  // ── The chat ────────────────────────────────────────────────────────────

  void attachChat(ZenoSessionChat chat) => _chat = chat;

  void detachChat(ZenoSessionChat chat) {
    if (!identical(_chat, chat)) return;
    // The chat was the conversation's record; carry on from what it had.
    _history
      ..clear()
      ..addAll(chat.recentHistory(40));
    _chat = null;
  }

  // ── Opening, docking, closing ─────────────────────────────────────────────

  /// Opens voice mode, or brings it back if it is docked. [docked] opens it
  /// straight into the pill - the tour's demo, asked over Home.
  Future<void> start({
    RealtimeSttProvider? service,
    Alignment from = fromMic,
    bool? muted,
    bool docked = false,
  }) async {
    if (isActive) {
      // Typing in Text Mode and asked to listen - the Zeno tab's
      // microphone, the tour's demo: the same conversation, aloud.
      if (_textMode) return _listenFromText(service: service, from: from, muted: muted, docked: docked);
      return docked ? resumeMic() : expand(from: from);
    }
    _begin();
    _muted = muted ?? !ZenoVoiceSound.on.value;
    _origin = docked ? dockOrigin : from;
    _view = docked ? ZenoSessionView.docked : ZenoSessionView.expanded;
    final voice = _voice ??= _makeVoice(service);
    unawaited(_tts.init());
    _tts.playing.addListener(_onTtsPlaying);
    notifyListeners();
    await voice.open();
    // Zeno speaks first - not on the tour's demo, which has its own words,
    // and not into a microphone that failed to open.
    if (!docked && !tour.active && voice.isOpen) {
      _greet(voice: true);
      return;
    }
    _touch();
  }

  /// Text Mode, from the floating orb: the conversation in a panel over the
  /// screen in front, typed. No microphone is made, asked for or opened -
  /// not even to be closed again: that would be a permission prompt and a
  /// paid speech connection for someone who asked to type.
  void startText() {
    if (isActive) return switchToText();
    _begin();
    _textMode = true;
    _view = ZenoSessionView.chat;
    notifyListeners();
    // After the panel is up, so its opening is written out as it arrives.
    _greet(voice: false);
  }

  /// Zeno opens the conversation (zeno_screen_help.dart): one short
  /// question about the page in front, shown - and in voice mode said -
  /// and the first line of the history the next turn sends, so the user's
  /// "a phone" answers it. Not saved with the conversation on its own: it
  /// is said again the next time.
  void _greet({required bool voice}) {
    final screen = screenContext;
    final o = ZenoScreenHelp.opener(
      screen: screen,
      voice: voice,
      firstName: _firstName ?? '',
      // Aloud, English only (zenoVoiceLanguage); typed, the user's language.
      language: voice ? zenoVoiceLanguage : ApiService.currentUserLanguage,
    );
    _heard = null;
    _reply = o.text;
    // Aloud, the opening waits for its voice as every reply does: put up at
    // once, it sat there whole while the audio was fetched, then was wiped
    // and written out again as Zeno said it.
    _holdFor(o.text, spoken: voice);
    _answered = o.text;
    _suggestions = o.replies;
    _opener = _addLine(fromZeno: true, text: o.text);
    _openerFor = screen;
    _history.add({'role': 'assistant', 'content': o.text});
    notifyListeners();
    if (voice && !_muted) {
      unawaited(_speak(o.text));
    } else {
      _touch();
    }
  }

  /// The user moved to another page before answering: Text Mode's opening
  /// is about the page they are on now. Once answered, it stays.
  void _regreet() {
    final o = _opener;
    if (o == null || !_textMode || _thinking || !identical(_lines.lastOrNull, o)) return;
    final screen = screenContext;
    if (screen == _openerFor) return;
    _lines.remove(o);
    if (_history.isNotEmpty && _history.last['content'] == o.text) _history.removeLast();
    _greet(voice: false);
  }

  /// A new session's first state, and its conversation picked up: from the
  /// Zeno tab while it is open, else from the saved one.
  void _begin() {
    _epoch++;
    _heard = null;
    _reply = null;
    _holdReply = false;
    _answered = null;
    _queued = null;
    _nudges = 0;
    _action = null;
    _phase = null;
    _thinking = false;
    _typing = false;
    _paused = false;
    _textMode = false;
    _voiceUsedUp = false;
    _draft = null;
    _suggestions = const [];
    _link = null;
    _opener = null;
    _opened = null;
    _guideVisited.clear();
    _history.clear();
    _lines.clear();
    final chat = _chat;
    if (chat != null) {
      final recent = chat.recentHistory(40);
      _history.addAll(recent);
      _lines.addAll(_linesOf(recent));
      _seeding = null;
      _restoring = false;
    } else {
      _restoring = true;
      _seeding = _seedFromStore(_epoch);
    }
  }

  ZenoVoiceController _makeVoice(RealtimeSttProvider? service) => ZenoVoiceController(
        onSubmit: send,
        // Voice listens in English only (zenoVoiceLanguage).
        languageKey: () => zenoVoiceLanguage,
        service: service ?? voiceService?.call(),
      )..addListener(_onVoice);

  Future<void> _seedFromStore(int epoch) async {
    // After the last session's own saves: one that ended a moment ago may
    // still be writing its last exchange, which this one must start with.
    await _storeWrites;
    final saved = await ZenoChatStore.load('assistant');
    // A session that has ended, or been replaced, has its own seed.
    if (epoch != _epoch) return;
    if (saved != null) {
      final h = saved.history;
      _history.insertAll(0, h.length > 40 ? h.sublist(h.length - 40) : h);
      final t = saved.turns.length > 40 ? saved.turns.sublist(saved.turns.length - 40) : saved.turns;
      _lines.insertAll(0, [
        for (final turn in t)
          if (turn.content.trim().isNotEmpty)
            ZenoChatLine(id: ++_lineId, fromZeno: turn.role != 'user', text: turn.content),
      ]);
    }
    _restoring = false;
    if (!_disposed) notifyListeners();
  }

  Iterable<ZenoChatLine> _linesOf(List<Map<String, String>> history) => [
        for (final h in history)
          if ((h['content'] ?? '').trim().isNotEmpty)
            ZenoChatLine(id: ++_lineId, fromZeno: h['role'] != 'user', text: h['content']!),
      ];

  ZenoChatLine _addLine({required bool fromZeno, required String text, String? retry}) {
    final line = ZenoChatLine(id: ++_lineId, fromZeno: fromZeno, text: text, retry: retry, live: true);
    _lines.add(line);
    // Bounded like the saved conversation: a long session must not grow
    // the panel's list without end.
    if (_lines.length > ZenoChatStore.maxTurns) _lines.removeAt(0);
    return line;
  }

  /// Voice mode's "Tap to show keyboard", and its offer of Text Mode once
  /// the day's voice is used: the microphone stops first - it would take
  /// what is said while typing, and there is one microphone
  /// (ZenoVoiceController's arbiter) - then the same conversation goes on
  /// in Text Mode's panel, over the same screen. In the Zeno tab it is the
  /// tab's own composer, as before.
  void switchToText() {
    if (!isActive) return startText();
    final chat = _chat;
    if (chat != null && chat.isFrontmost) {
      end();
      chat.focusComposer();
      return;
    }
    // Before the microphone closes: _onVoice must find a typed session,
    // not a closed microphone under the full view to dock.
    _textMode = true;
    _typing = false;
    _paused = false;
    _view = ZenoSessionView.chat;
    interrupt();
    pauseMic();
  }

  /// From Text Mode back to listening, in the same conversation.
  Future<void> _listenFromText({
    RealtimeSttProvider? service,
    required Alignment from,
    bool? muted,
    required bool docked,
  }) async {
    _textMode = false;
    _typing = false;
    _paused = false;
    // Asked for again: after midnight it is there, and before it the next
    // turn says so again.
    _voiceUsedUp = false;
    _muted = muted ?? !ZenoVoiceSound.on.value;
    _origin = docked ? dockOrigin : from;
    _view = docked ? ZenoSessionView.docked : ZenoSessionView.expanded;
    final voice = _voice ??= _makeVoice(service);
    unawaited(_tts.init());
    // Once: a session that began aloud is listening for it already.
    _tts.playing
      ..removeListener(_onTtsPlaying)
      ..addListener(_onTtsPlaying);
    notifyListeners();
    await voice.open();
    _touch();
  }

  /// Full screen again, listening - or, in Text Mode, the panel again.
  Future<void> expand({Alignment? from}) async {
    if (!isActive) return;
    if (_textMode) {
      _view = ZenoSessionView.chat;
      notifyListeners();
      return;
    }
    _origin = from ?? dockOrigin;
    _view = ZenoSessionView.expanded;
    _typing = false;
    _nudges = 0;
    // The day's voice used: the full view says so and offers Text Mode,
    // with the microphone still shut.
    _paused = _voiceUsedUp;
    notifyListeners();
    final voice = _voice;
    if (voice != null && !voice.isOpen && !_voiceUsedUp) await voice.open();
    _touch();
  }

  /// Down to the pill, still listening - or Text Mode's panel minimised to
  /// its pill, over the screen it would otherwise cover.
  void dock() {
    if (_view != ZenoSessionView.expanded && _view != ZenoSessionView.chat) return;
    _origin = dockOrigin;
    _view = ZenoSessionView.docked;
    _paused = false;
    notifyListeners();
    // Over a screen, a silence is someone reading: the longer wait.
    _touch();
  }

  /// Ends the session: the microphone closes and Zeno leaves the screen.
  void end() {
    if (!isActive) return;
    _epoch++;
    if (_view == ZenoSessionView.docked) _origin = dockOrigin;
    _view = ZenoSessionView.closed;
    _typing = false;
    _paused = false;
    _textMode = false;
    _voiceUsedUp = false;
    _draft = null;
    _thinking = false;
    _queued = null;
    _cancelTimers();
    _tts.playing.removeListener(_onTtsPlaying);
    if (_speakingSelf || _tts.isSpeaking) unawaited(_tts.stop());
    final voice = _voice;
    if (voice != null && voice.isOpen) _closing = voice.close();
    notifyListeners();
  }

  /// The pill's microphone button: stop listening, the session stays.
  void pauseMic() {
    final voice = _voice;
    _quiet?.cancel();
    if (voice != null && voice.isOpen) _closing = voice.close();
    notifyListeners();
  }

  /// ...and start again. Not under Text Mode, which has no microphone to
  /// resume: listening from there is start()'s.
  Future<void> resumeMic() async {
    if (!isActive || _textMode) return;
    _typing = false;
    _paused = false;
    // Asked to listen again: after midnight voice is back, and before it
    // the next turn's refusal says so again.
    _voiceUsedUp = false;
    _nudges = 0;
    notifyListeners();
    await _voice?.open();
    _touch();
  }

  /// Voice mode's Pause: Zeno stops talking, the microphone stops, and the
  /// full-screen view stays as it is until [resumeListening].
  void pauseListening() {
    if (!isActive) return;
    // Before the microphone closes: its close is announced synchronously,
    // and _onVoice must already know this is the user's doing.
    _paused = true;
    interrupt();
    pauseMic();
  }

  /// Pause's other half.
  Future<void> resumeListening() => resumeMic();

  /// The pill's keyboard button (voice mode's full view has switchToText).
  /// In the Zeno tab that is the tab's own composer; anywhere else, the
  /// pill becomes a text field. Either way the microphone stops - it would
  /// take what the user says while typing.
  void typeInstead() {
    final chat = _chat;
    if (chat != null && chat.isFrontmost) {
      end();
      chat.focusComposer();
      return;
    }
    _typing = true;
    if (_view == ZenoSessionView.expanded) {
      _origin = dockOrigin;
      _view = ZenoSessionView.docked;
    }
    pauseMic();
  }

  void closeTyping() {
    _typing = false;
    notifyListeners();
  }

  /// Moves the pill to the top of the screen or back to the bottom.
  void movePill({required bool top}) {
    if (_pillAtTop == top) return;
    _pillAtTop = top;
    notifyListeners();
  }

  void foldGuide(bool folded) {
    if (_guideFolded == folded) return;
    _guideFolded = folded;
    notifyListeners();
  }

  void toggleMute() {
    _muted = !_muted;
    // Kept for next time: muted once, muted until turned on again.
    unawaited(ZenoVoiceSound.set(!_muted));
    if (_muted) interrupt();
    notifyListeners();
  }

  /// Stop Zeno mid-sentence and listen.
  void interrupt() {
    _releaseReply();
    unawaited(_tts.stop());
    _voice?.setZenoSpeaking(false);
  }

  // ── A turn ────────────────────────────────────────────────────────────────

  /// One turn, spoken or typed into the pill - the same turn the Zeno tab
  /// sends (POST /zeno/assistant/turn).
  Future<void> send(String text) async {
    text = text.trim();
    if (text.isEmpty || !isActive) return;
    _nudges = 0;
    // The tour's "next" and "stop", and its demo's answer, are the tour's;
    // anything else ends it and is answered as usual.
    if (tour.active && tour.handleSpeech(text)) {
      _heard = text;
      notifyListeners();
      _touch();
      return;
    }
    if (!tour.active && isTourRequest(text)) {
      _heard = text;
      // Out of the tour's way: its card shows over the screens it opens.
      if (expanded || chatting) dock();
      notifyListeners();
      tour.begin(firstName: _firstName, language: ApiService.currentUserLanguage);
      return;
    }
    if (_thinking) {
      // Said while Zeno works out its last answer: the rest of the
      // sentence, or the next thing. Kept, and sent once that answer is in.
      _queued = _queued == null ? text : '$_queued $text';
      return;
    }
    final epoch = _epoch;
    await _seeding;
    if (epoch != _epoch) return;
    _beat?.cancel();
    _heard = text;
    _reply = null;
    _holdReply = false;
    _action = null;
    _phase = null;
    _thinking = true;
    // The last reply's chips answered the last question, not this one.
    _suggestions = const [];
    _link = null;
    final asked = _addLine(fromZeno: false, text: text);
    _touch();
    notifyListeners();

    // Taken before this message joins the conversation: the server adds
    // it after the history itself.
    final chat = _chat;
    final history = _context(chat, 20);
    // The Zeno tab's own history does not have Zeno's opening line.
    final opener = _opener;
    if (chat != null && opener != null && !history.any((h) => h['content'] == opener.text)) {
      history.add({'role': 'assistant', 'content': opener.text});
    }
    _opener = null;
    _history.add({'role': 'user', 'content': text});
    chat?.sessionHeard(text);
    // Spoken only while the microphone is open: a turn typed into Text
    // Mode is never one of the day's voice requests.
    final spoken = listening;

    final result = await _repository.turn(
      message: text,
      history: history,
      // Text Mode answers in the user's language; voice mode, read out by
      // the English voice, in English (zenoVoiceLanguage).
      language: _textMode ? ApiService.currentUserLanguage : zenoVoiceLanguage,
      voice: spoken,
      // The voice session is the general assistant. The server stores the
      // turn before answering and the reply after, under this attempt's id.
      conversationMode: 'assistant',
      clientTurnId: newClientTurnId(),
      // Where the user is as they send it: Text Mode stays open from screen
      // to screen, and so does voice in its pill.
      screenContext: screenContext?.wire,
    );

    switch (result) {
      case Success(:final data):
        final reply = data.reply.isEmpty && data.action != null ? ZenoActionRunner.label(data.action!) : data.reply;
        _history.add({'role': 'assistant', 'content': reply});
        // Recorded even when the session has ended meanwhile: the user
        // asked, and the answer belongs in the conversation.
        if (identical(_chat, chat) && chat != null) {
          chat.sessionAnswered(reply, data.action, suggestions: data.suggestions, link: data.link);
        } else {
          _saveToStore(user: chat == null ? text : null, reply: reply);
        }
        if (epoch != _epoch) return;
        _thinking = false;
        _reply = reply;
        _holdFor(reply);
        _answered = reply;
        _action = data.action;
        _phase = data.action == null ? null : ZenoActionPhase.pending;
        _suggestions = data.suggestions;
        _link = data.link;
        _addLine(fromZeno: true, text: reply);
        _guideVisited.clear();
        _guideFolded = false;
        notifyListeners();
        _afterReply(epoch);
        // After a screen it opens by itself has opened, not instead of it.
        _sendQueued(after: data.action?.runsByItself == true
            ? Duration(milliseconds: expanded ? 1500 : 1100)
            : Duration.zero);
      case Failure(:final message, :final statusCode, :final details):
        _history.removeLast();
        if (identical(_chat, chat)) chat?.sessionFailed(text);
        if (epoch != _epoch) return;
        _thinking = false;
        if (statusCode == 402) {
          // Voice needs a plan, or today's voice requests are used: say so
          // in the server's words (when they renew), and stop listening -
          // every further sentence would be refused the same way. Typing
          // is never refused for it, so Text Mode is offered, starting
          // with what was just said.
          _reply = message;
          _queued = null;
          if (spoken && details?['feature'] == 'voice_requests') {
            _voiceUsedUp = true;
            _draft = text;
            _lines.remove(asked);
            // The full view stays up to say so, rather than fold into the
            // pill with the microphone.
            if (expanded) _paused = true;
            interrupt();
          }
          _addLine(fromZeno: true, text: message);
          pauseMic();
        } else {
          _reply = "I couldn't reach Zeno just now. Try again in a moment.";
          _addLine(fromZeno: true, text: _reply!, retry: text);
          _sendQueued();
        }
        notifyListeners();
    }
  }

  /// Text Mode's "Try again", on a reply that never came: the exchange
  /// makes way for the new attempt, as in the Zeno tab.
  Future<void> retry(ZenoChatLine failed) async {
    final text = failed.retry;
    if (text == null || _thinking || !identical(_lines.lastOrNull, failed)) return;
    _lines.removeLast();
    final asked = _lines.lastOrNull;
    if (asked != null && !asked.fromZeno && asked.text == text) _lines.removeLast();
    notifyListeners();
    await send(text);
  }

  void _sendQueued({Duration after = Duration.zero}) {
    final queued = _queued;
    if (queued == null) return;
    _queued = null;
    final epoch = _epoch;
    _queueTimer?.cancel();
    _queueTimer = Timer(after, () {
      if (epoch == _epoch && isActive) unawaited(send(queued));
    });
  }

  List<Map<String, String>> _context(ZenoSessionChat? chat, int count) {
    final h = chat?.recentHistory(count) ?? _history;
    return h.length > count ? h.sublist(h.length - count) : List.of(h);
  }

  /// A turn the Zeno tab wasn't open for, added to its saved conversation.
  /// Chained, so two quick turns can't each read the conversation before
  /// the other has written it and lose one.
  void _saveToStore({String? user, required String reply}) {
    _storeWrites = _storeWrites.then((_) async {
      final saved = await ZenoChatStore.load('assistant');
      final turns = [...?saved?.turns];
      final history = [...?saved?.history];
      if (user != null) {
        turns.add(ZenoStoredTurn(role: 'user', content: user));
        history.add({'role': 'user', 'content': user});
      }
      turns.add(ZenoStoredTurn(role: 'broker', content: reply));
      history.add({'role': 'assistant', 'content': reply});
      await ZenoChatStore.save(
        'assistant',
        ZenoConversation(turns: turns, history: history, savedAt: DateTime.now().toUtc()),
      );
    }).catchError((_) {});
  }

  /// Say it, and do what it said - on a short beat, so the reply lands
  /// before the screen changes (the Zeno tab does the same, _afterReply).
  void _afterReply(int epoch) {
    final reply = _reply ?? '';
    // Not out loud over a pause: the answer to something asked just before
    // the user paused is on screen, and the voice waits to be resumed. Nor
    // in Text Mode, which is read.
    if (!_muted && !_paused && !_textMode && reply.isNotEmpty) unawaited(_speak(reply));
    final action = _action;
    if (action == null || !action.runsByItself) return;
    _beat?.cancel();
    _beat = Timer(Duration(milliseconds: expanded ? 1100 : 750), () {
      if (epoch == _epoch && _phase == ZenoActionPhase.pending) unawaited(runAction());
    });
  }

  // ── Doing it ──────────────────────────────────────────────────────────────

  /// Opens the screen, search or chat Zeno said it would - and stays.
  Future<void> runAction() async {
    final action = _action;
    final nav = routes.navigator;
    if (action == null || action.type == ZenoActionType.call || action.type == ZenoActionType.guide) return;
    if (nav == null) {
      _phase = ZenoActionPhase.dismissed;
      notifyListeners();
      return;
    }
    _phase = ZenoActionPhase.running;
    _burst++;
    // The Buying Agent is a voice conversation of its own, with its own
    // microphone and its own spoken replies: Zeno hands over rather than
    // talk over it.
    final handOver = action.type == ZenoActionType.findForMe ||
        (action.type == ZenoActionType.navigate && action.destination == 'buying_agent');
    // What was said, for the Buying Agent to carry on from (taken before
    // the session ends): the hunt opened with nothing used to ask it all
    // again - "what are you looking for?" - after the user had just said.
    final said = action.type == ZenoActionType.findForMe ? _context(_chat, 12) : const <Map<String, String>>[];
    if (handOver) {
      end();
    } else {
      dock();
      notifyListeners();
    }
    final ok = await _open(nav, (replace) => ZenoActionRunner.runOn(nav, action, replace: replace, handover: said),
        home: action.type == ZenoActionType.navigate && action.destination == 'home');
    if (_action == action && _phase == ZenoActionPhase.running) {
      _phase = ok ? ZenoActionPhase.done : ZenoActionPhase.dismissed;
      notifyListeners();
    }
  }

  Future<bool> _open(NavigatorState nav, Future<bool> Function(bool replace) go, {required bool home}) async {
    final replace = !home && _opened != null && identical(routes.top, _opened);
    final ok = await go(replace);
    _opened = ok && !home ? routes.top : null;
    return ok;
  }

  /// A guide step's "Take me there". The guide stays, folded above the
  /// pill, for the next step.
  Future<void> openStep(int index) async {
    final steps = _action?.guide?.steps;
    final nav = routes.navigator;
    if (steps == null || index < 0 || index >= steps.length || nav == null) return;
    final destination = steps[index].destination;
    if (destination == null) return;
    _guideVisited.add(index);
    _guideFolded = true;
    _burst++;
    dock();
    notifyListeners();
    await _open(nav, (replace) => ZenoActionRunner.openDestination(nav, destination, replace: replace),
        home: destination == 'home');
  }

  /// The user tapped Call - the only way a call starts from Zeno.
  Future<void> confirmCall() async {
    final action = _action;
    final who = action?.target;
    final nav = routes.navigator;
    if (action == null || who == null || nav == null) return;
    _phase = ZenoActionPhase.running;
    _burst++;
    // The call needs the microphone this session is holding. Bounded, as
    // the Zeno tab's is: a dead socket's close handshake never comes, and
    // the recorder is released in close()'s first steps.
    end();
    await (_closing ?? Future<void>.value()).timeout(const Duration(milliseconds: 600), onTimeout: () {});
    await ZenoActionRunner.callOn(nav, who, video: action.video);
  }

  void choose(ZenoContact who) {
    final action = _action;
    if (action == null) return;
    _action = action.choose(who);
    notifyListeners();
    // A chat just opens; a call still asks.
    if (action.type != ZenoActionType.call) unawaited(runAction());
  }

  void dismissAction() {
    if (_action == null) return;
    _phase = ZenoActionPhase.dismissed;
    notifyListeners();
  }

  // ── Speaking and listening ────────────────────────────────────────────────

  Future<void> _speak(String text, {String? language}) async {
    final voice = _voice;
    _speakingSelf = true;
    voice?.setZenoSpeaking(true);
    // Bounded by how long the reply can take to say, as in the Zeno tab: a
    // player that never reports the end must not leave the session deaf.
    final words = text.split(RegExp(r'\s+')).length;
    final done = Completer<void>();
    void finish() {
      if (!done.isCompleted) done.complete();
    }

    _speakCap?.cancel();
    _speakCap = Timer(Duration(milliseconds: (6000 + 450 * words).clamp(6000, 60000)), finish);
    if (_holdReply) {
      _holdCap?.cancel();
      _holdCap = Timer(_holdLimit, _releaseReply);
    }
    unawaited(_tts
        .speakToEnd(text, language: language ?? zenoVoiceLanguage)
        .whenComplete(() {
      // No voice came (none for the language, the service down): the words.
      _releaseReply();
      finish();
    }));
    await done.future;
    _speakCap?.cancel();
    _speakingSelf = false;
    voice?.setZenoSpeaking(false);
    _touch();
  }

  /// Anything read aloud anywhere in the app - the negotiation room's
  /// replies, the Buying Agent's - is not the user talking.
  void _onTtsPlaying() {
    // The voice has started: its words go up with it.
    if (_tts.playing.value && _speakingSelf) _releaseReply(spoken: true);
    final voice = _voice;
    if (voice == null || !voice.isOpen || _speakingSelf) return;
    voice.setZenoSpeaking(_tts.playing.value);
  }

  void _onVoice() {
    final voice = _voice!;
    final open = voice.isOpen;
    if (open != _wasListening) {
      _wasListening = open;
      // Closed by something other than this session - another voice card
      // took the microphone, or Zeno stepped back after a silence: the
      // session stays, docked, with "Tap to talk".
      if (!open && _view == ZenoSessionView.expanded && !_paused) {
        _origin = dockOrigin;
        _view = ZenoSessionView.docked;
      }
      if (!open) _quiet?.cancel();
      notifyListeners();
      return;
    }
    if (!open) return;
    final userTalking = voice.interim.isNotEmpty ||
        voice.hasSendableText ||
        voice.state == VoiceSessionState.processing ||
        voice.state == VoiceSessionState.readyToSend;
    if (userTalking) _nudges = 0;
    if (userTalking || voice.state != VoiceSessionState.listening) _touch();
  }

  /// Something happened: the quiet clock starts again, from wherever the
  /// check-ins have got to.
  void _touch() {
    _quiet?.cancel();
    if (!isActive || !listening) return;
    _quiet = Timer(_quietDelay, _onQuiet);
  }

  Duration get _quietDelay => docked
      ? (_nudges == 0 ? browsingCheckInAfter : browsingRestAfter)
      : switch (_nudges) {
          0 => checkInAfter,
          1 => checkInAgainAfter,
          _ => restAfter,
        };

  /// The silence has lasted: check in, or - after enough check-ins - rest.
  void _onQuiet() {
    final voice = _voice;
    if (voice == null || !voice.isOpen || !isActive) return;
    final busy = _thinking ||
        _speakingSelf ||
        tour.active ||
        voice.state != VoiceSessionState.listening ||
        voice.interim.isNotEmpty ||
        voice.hasSendableText;
    if (busy) {
      _touch();
      return;
    }
    final checkIns = docked ? 1 : 2;
    if (_nudges >= checkIns) {
      unawaited(_rest());
      return;
    }
    final line = _checkIns.checkIn(
      ZenoCheckIns.momentAfter(_answered, docked: docked),
      nudge: _nudges,
      firstName: _firstName,
      language: zenoVoiceLanguage,
    );
    _nudges++;
    // The check-in is not an answer to what was asked before: that line
    // would sit above it in the voice view's captions.
    _heard = null;
    _reply = line.text;
    _holdFor(line.text);
    notifyListeners();
    if (_muted) {
      _touch();
    } else {
      unawaited(_speak(line.text, language: line.language));
    }
  }

  /// Zeno says it is stepping back, then the microphone stops.
  Future<void> _rest() async {
    final epoch = _epoch;
    final line = _checkIns.resting(firstName: _firstName, language: zenoVoiceLanguage);
    _heard = null;
    _reply = line.text;
    _holdFor(line.text);
    notifyListeners();
    if (!_muted) await _speak(line.text, language: line.language);
    if (epoch != _epoch || !isActive) return;
    final voice = _voice;
    // Spoke up as Zeno said it: the conversation goes on.
    if (voice != null && (voice.interim.isNotEmpty || voice.hasSendableText || _thinking)) {
      _nudges = 0;
      _touch();
      return;
    }
    _nudges = 0;
    pauseMic();
  }

  static String? get _firstName {
    final n = ApiService.currentUserName?.trim() ?? '';
    return n.isEmpty ? null : n.split(RegExp(r'\s+')).first;
  }

  void _onRoutePushed(Route<dynamic> route) {
    if (_endsOn.contains(route.settings.name)) {
      end();
      tour.end();
    }
  }

  // ── The screen in front ───────────────────────────────────────────────────

  void _onTopChanged() {
    // Told after the frame: the Navigator reports its first route while it
    // is itself being built, and nothing may rebuild then.
    if (!_screenNotifyScheduled) {
      _screenNotifyScheduled = true;
      SchedulerBinding.instance.addPostFrameCallback((_) {
        _screenNotifyScheduled = false;
        if (_disposed) return;
        screenChanged.value++;
        // What Zeno offers first follows the page (Text Mode's opening,
        // voice mode's). Only redrawn: nothing is sent, nothing cleared.
        final now = screenContext;
        if (now != _shownContext) {
          _shownContext = now;
          _regreet();
          notifyListeners();
        }
      });
      SchedulerBinding.instance.ensureVisualUpdate();
    }
    unawaited(_maybeOfferTour());
  }

  /// Whether [route] is Home: the first screen, and not the splash or
  /// sign-in on its way to it.
  static bool _isHome(Route<dynamic>? route) =>
      route != null && route.isFirst && route is PageRoute && !_noTourOn.contains(route.settings.name);

  /// A new account, and Home in front: Zeno offers the tour - once, after
  /// a moment for Home to draw itself.
  Future<void> _maybeOfferTour() async {
    final user = ApiService.currentUserId;
    if (user == null || _tourOfferScheduled || tour.active || isActive) return;
    if (!_isHome(routes.top)) return;
    if (!await ZenoTourStore.isPending(user)) return;
    if (_disposed || _tourOfferScheduled) return;
    _tourOfferScheduled = true;
    _tourOffer?.cancel();
    _tourOffer = Timer(const Duration(milliseconds: 1400), () {
      _tourOfferScheduled = false;
      if (_disposed || ApiService.currentUserId != user || tour.active || isActive) return;
      if (!_isHome(routes.top)) return;
      unawaited(ZenoTourStore.markOffered(user));
      tour.offer(firstName: _firstName, language: ApiService.currentUserLanguage, askLanguage: true);
    });
  }

  /// The tour, from anywhere - "show me around".
  void startTour() {
    if (isActive && (expanded || chatting)) dock();
    tour.begin(firstName: _firstName, language: ApiService.currentUserLanguage);
  }

  /// Zeno's introduction - the conversation a new account is offered -
  /// from How BROKA works and Settings. The tour of the screens is one of
  /// the ways out of it.
  void meetZeno() {
    if (isActive && (expanded || chatting)) dock();
    tour.offer(firstName: _firstName, language: ApiService.currentUserLanguage, askLanguage: true);
  }

  /// A question asked during the guide, typed into its card: the guide
  /// ends and Zeno answers it like any other turn. Typed, so the
  /// microphone stays shut; in Kiswahili Zeno answers in text only. Asked
  /// from Text Mode, the answer is in its panel.
  Future<void> askFromTour(String text) async {
    final q = text.trim();
    if (q.isEmpty) return;
    final voiced = tour.voiced;
    tour.end();
    if (!isActive) await start(docked: true, muted: _muted || !voiced);
    if (_textMode) {
      await expand();
    } else {
      typeInstead();
    }
    await send(q);
  }

  // ── ZenoTourHost ──────────────────────────────────────────────────────────

  @override
  Future<void> tourNavigate(String destination) async {
    final nav = routes.navigator;
    if (nav == null) return;
    if (expanded || chatting) dock();
    _burst++;
    notifyListeners();
    await _open(nav, (replace) => ZenoActionRunner.openDestination(nav, destination, replace: replace),
        home: destination == 'home');
  }

  @override
  Future<void> tourSay(String text, String language) async {
    if (_muted) return;
    await _speak(text, language: language);
  }

  @override
  void tourStopSpeaking() {
    if (_speakingSelf || _tts.isSpeaking) unawaited(_tts.stop());
  }

  @override
  Future<void> tourFindForMe(String query) async {
    final nav = routes.navigator;
    if (nav == null) return;
    // The Buying Agent has a voice of its own: Zeno hands over, as it does
    // for a spoken "find me one".
    if (isActive) end();
    _opened = null;
    await ZenoActionRunner.runOn(nav, ZenoAction(type: ZenoActionType.findForMe, query: query));
  }

  @override
  Future<void> tourListen() => start(docked: true, muted: _muted);

  @override
  Future<void> tourOpenPlans() async {
    final nav = routes.navigator;
    if (nav == null) return;
    _opened = null;
    await nav.pushNamed('/premium');
  }

  void _cancelTimers() {
    _beat?.cancel();
    _quiet?.cancel();
    _speakCap?.cancel();
    _holdCap?.cancel();
    _holdReply = false;
    _queueTimer?.cancel();
  }

  /// The host is going away: nothing may keep listening or ticking.
  void stopForDispose() {
    _epoch++;
    _view = ZenoSessionView.closed;
    _cancelTimers();
    _tourOffer?.cancel();
    tour.hold();
    _tts.playing.removeListener(_onTtsPlaying);
    _voice?.stopForDispose();
  }

  @override
  void dispose() {
    stopForDispose();
    _disposed = true;
    tour.dispose();
    screenChanged.dispose();
    _voice?.removeListener(_onVoice);
    _voice?.dispose();
    super.dispose();
  }
}

/// Puts [session] where the screens under the host can find it
/// (ZenoSession.maybeOf).
class ZenoSessionScope extends InheritedWidget {
  const ZenoSessionScope({super.key, required this.session, required super.child});

  final ZenoSession session;

  @override
  bool updateShouldNotify(ZenoSessionScope oldWidget) => !identical(oldWidget.session, session);
}
