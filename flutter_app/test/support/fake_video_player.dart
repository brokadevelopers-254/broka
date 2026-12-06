// Stands in for the platform's video player (ExoPlayer, AVPlayer) in widget
// tests, behind video_player's own platform interface.
//
// The real one needs a device. This one answers from memory and keeps a
// record of what the app asked it for, which is what the explainer's tests
// are about: which address the player opens (the exact video), that nothing
// is created until a tap (the card costs a picture, not a decoder), that the
// player is released when the screen closes, and what happens when the video
// cannot be played. What it cannot say is whether ExoPlayer really plays the
// file - that needs a phone.
//
// Install it with [FakeVideoPlayer.install] in a test; it puts the previous
// platform back afterwards.
import 'dart:async';

import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter/widgets.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:video_player_platform_interface/video_player_platform_interface.dart';

class FakeVideoPlayer extends VideoPlayerPlatform with MockPlatformInterfaceMixin {
  FakeVideoPlayer({this.duration = const Duration(seconds: 75, milliseconds: 440), this.size = const Size(1112, 624)});

  /// What the "file" turns out to be once opened: the real one is 75.44 s,
  /// 1112x624.
  final Duration duration;
  final Size size;

  /// When set, opening fails the way a dead connection does.
  bool failToOpen = false;

  /// When set, the platform does not answer at all until [answer] is called:
  /// a slow link, to see the screen while the video is being found.
  bool holdAnswer = false;

  /// Every address a player was created for, in order.
  final List<DataSource> created = [];

  /// Calls, by player id, in order: 'play', 'pause', 'seek:<ms>', 'dispose'.
  final Map<int, List<String>> calls = {};

  /// Where playback "is", for getPosition.
  Duration position = Duration.zero;

  final Map<int, StreamController<VideoEvent>> _events = {};
  int _nextId = 1;

  VideoPlayerPlatform? _previous;

  void install() {
    _previous = VideoPlayerPlatform.instance;
    VideoPlayerPlatform.instance = this;
  }

  void uninstall() {
    final previous = _previous;
    if (previous != null) VideoPlayerPlatform.instance = previous;
    for (final c in _events.values) {
      unawaited(c.close());
    }
  }

  /// Players created and not yet disposed.
  int get live => calls.values.where((c) => !c.contains('dispose')).length;

  List<String> callsFor(int id) => calls[id] ?? const [];

  /// The platform telling the app something, as ExoPlayer would.
  void emit(int id, VideoEvent event) => _events[id]?.add(event);

  /// The platform failing part-way through, as ExoPlayer does on a dead link.
  void emitError(int id, Object error) => _events[id]?.addError(error);

  void _record(int id, String call) => (calls[id] ??= []).add(call);

  // ── VideoPlayerPlatform ───────────────────────────────────────────────

  @override
  Future<void> init() async {}

  @override
  Future<int?> create(DataSource dataSource) async {
    created.add(dataSource);
    final id = _nextId++;
    calls[id] = [];
    final events = StreamController<VideoEvent>();
    _events[id] = events;
    // The platform answers "initialized" once it has opened the file, or an
    // error if it could not. Either arrives after the stream is listened to.
    if (!holdAnswer) scheduleMicrotask(() => answer(id));
    return id;
  }

  /// The platform's answer to opening player [id]: the file, or the failure.
  void answer(int id) {
    final events = _events[id];
    if (events == null || events.isClosed) return;
    if (failToOpen) {
      events.addError(PlatformException(code: 'VideoError', message: 'Source error'));
    } else {
      events.add(VideoEvent(eventType: VideoEventType.initialized, duration: duration, size: size));
    }
  }

  @override
  Stream<VideoEvent> videoEventsFor(int textureId) => _events[textureId]!.stream;

  @override
  Future<void> play(int textureId) async => _record(textureId, 'play');

  @override
  Future<void> pause(int textureId) async => _record(textureId, 'pause');

  @override
  Future<void> seekTo(int textureId, Duration position) async {
    _record(textureId, 'seek:${position.inMilliseconds}');
    this.position = position;
  }

  @override
  Future<Duration> getPosition(int textureId) async => position;

  @override
  Future<void> setLooping(int textureId, bool looping) async {}

  @override
  Future<void> setVolume(int textureId, double volume) async {}

  @override
  Future<void> setPlaybackSpeed(int textureId, double speed) async {}

  @override
  Future<void> setMixWithOthers(bool mixWithOthers) async {}

  @override
  Future<void> dispose(int textureId) async {
    _record(textureId, 'dispose');
    await _events[textureId]?.close();
  }

  @override
  Widget buildView(int textureId) => SizedBox.expand(key: ValueKey('video-view:$textureId'));
}
