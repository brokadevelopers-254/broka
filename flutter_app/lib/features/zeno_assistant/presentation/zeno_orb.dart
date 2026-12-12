// Zeno's orb - what the user talks to in voice mode.
//
// It is the whole of voice mode's feedback, so each state has to be told
// apart at a glance, from across a room:
//
//   waking     rings collapsing inward while the microphone comes up
//   listening  the plasma swells with the user's voice, the spectrum ring
//              around it dances to the microphone level, and particles are
//              drawn in towards it
//   thinking   the plasma knots and spins, a comet circles, particles swirl
//   speaking   the orb pulses to a speech rhythm and throws ripples out
//   error      it dims and stills
//
// and [burst] fires a shockwave - an action has been taken.
//
// 2026-10-10: with [face], Zeno's own face sits at the heart of it - the
// avatar Home, the nav bar and every chat show - so voice mode is plainly
// BROKA's Zeno, not a generic glowing blob. It swells a little with the
// voice it hears and the words it says.
//
// 2026-10-12: voice mode's centre became a wireframe globe in three
// gyroscope rings, in place of the face, which made the full-screen
// assistant look like a toy.
//
// 2026-12-11: with [halo], voice mode's centre was a soft holographic orb
// instead: glows with no edge at all and a waveform at its heart. The globe
// and its rings read as a HUD - busy, and forever turning.
//
// 2026-12-12: the halo is a glass sphere with an edge (_SpherePainter), to
// the reference the user sent: seen on a phone, the edgeless glow was a
// blur behind the words rather than a thing to talk to. A dark body that
// the conversation is written inside, a fine luminous rim, two thin rings
// round it, and five waveform bars near its top (see the painter). It never
// changes size or place; what changes with the state is only how it is lit
// and how the bars move, so nothing on the screen jumps as the conversation
// goes from listening to thinking to speaking.
//
// 2026-12-13: from the phone again, beside the reference: the body was a
// bright blue ball and the light belongs at the edge. The body is dark and
// nearly clear now, the rim bright with a bloom, the rings long arcs of
// light that swing slowly, the waveform five thin bars. The voice screen
// floats the whole sphere gently (zeno_live_overlay.dart); it still never
// jumps with a change of state.
//
// Performance: one Ticker drives a model the painter listens to, so a frame
// repaints this orb and nothing else - no setState, no rebuild of the
// captions or the conversation underneath. Glows are gradients rather than
// blurs, except one soft blur on the outer plasma. Under reduced motion there
// is no ticker at all: the orb is drawn once, in its state's colours.
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import '../../../main.dart' show BrokaColors;
import '../../../theme/motion.dart';
import '../../../widgets/zeno_avatar.dart';

enum ZenoOrbMode { waking, listening, thinking, speaking, error }

class ZenoOrb extends StatefulWidget {
  const ZenoOrb({
    super.key,
    required this.mode,
    this.level = 0,
    this.burst = 0,
    this.size = 280,
    this.face = false,
    this.halo = false,
    this.dim = false,
    this.waveOpacity = 1,
  });

  final ZenoOrbMode mode;

  /// Microphone loudness, 0..1 (ZenoVoiceController.level).
  final double level;

  /// Goes up by one for each shockwave.
  final int burst;
  final double size;

  /// Zeno's face at the centre.
  final bool face;

  /// Voice mode's glass sphere, with its rings and waveform bars, in place
  /// of the plasma. The canvas is the stage's width: the sphere is
  /// [sphereShare] of it, the rings reach nearly to its edges.
  final bool halo;

  /// [halo]: the sphere's radius, as a share of half the canvas.
  static const sphereShare = 0.72;

  /// [halo]: how far above the centre the waveform bars sit, in sphere
  /// radii - the words below them, inside the sphere, keep clear of it.
  static const barsAt = 0.5;

  /// [halo]: glowing low - voice mode paused.
  final bool dim;

  /// [halo]: how strongly the waveform bars show.
  final double waveOpacity;

  @override
  State<ZenoOrb> createState() => _ZenoOrbState();
}

class _ZenoOrbState extends State<ZenoOrb> with SingleTickerProviderStateMixin {
  late final Ticker _ticker = createTicker(_tick);
  final _model = _OrbModel();
  Duration _last = Duration.zero;

  bool get _still => BrokaMotion.reduced(context);

  @override
  void initState() {
    super.initState();
    // Where the halo's glow and waveform start: as asked, not eased in.
    _model.particlesOn = !widget.halo;
    _model.lit = _model.litTarget = widget.dim ? _dimmed : 1;
    _model.waveShown = _model.waveTarget = widget.waveOpacity;
  }

  /// How brightly a paused halo glows.
  static const _dimmed = 0.5;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _model.mode = widget.mode;
    if (_still) {
      if (_ticker.isActive) _ticker.stop();
      _model.settle(widget.level);
    } else if (!_ticker.isActive) {
      _last = Duration.zero;
      _ticker.start();
    }
  }

  @override
  void didUpdateWidget(ZenoOrb old) {
    super.didUpdateWidget(old);
    _model.mode = widget.mode;
    _model.level = widget.level;
    _model.particlesOn = !widget.halo;
    _model.litTarget = widget.dim ? _dimmed : 1;
    _model.waveTarget = widget.waveOpacity;
    if (widget.burst > old.burst) _model.shockwave();
    if (_still) _model.settle(widget.level);
  }

  @override
  void dispose() {
    _ticker.dispose();
    _model.dispose();
    super.dispose();
  }

  void _tick(Duration elapsed) {
    final dt = ((elapsed - _last).inMicroseconds / 1e6).clamp(0.0, 0.05);
    _last = elapsed;
    _model.advance(dt, widget.level);
  }

  @override
  Widget build(BuildContext context) => Semantics(
        label: switch (widget.mode) {
          ZenoOrbMode.waking => 'Zeno is getting ready',
          ZenoOrbMode.listening => 'Zeno is listening',
          ZenoOrbMode.thinking => 'Zeno is thinking',
          ZenoOrbMode.speaking => 'Zeno is speaking',
          ZenoOrbMode.error => 'Voice stopped',
        },
        child: RepaintBoundary(
          child: SizedBox.square(
            dimension: widget.size,
            child: CustomPaint(
              painter: widget.halo
                  ? _SpherePainter(_model, pixelRatio: MediaQuery.maybeDevicePixelRatioOf(context) ?? 1)
                  : _OrbPainter(_model),
              child: widget.face
                  ? Center(
                      // Rebuilds only the transform each frame; the image
                      // is built once.
                      child: AnimatedBuilder(
                        animation: _model,
                        builder: (_, child) => Opacity(
                          opacity: 1 - 0.45 * _model.mix[ZenoOrbMode.error]!,
                          child: Transform.scale(
                            scale: 1 + 0.05 * _model.energy + 0.05 * _model.voice,
                            child: child,
                          ),
                        ),
                        child: ZenoAvatar(size: widget.size * 0.34, glow: true),
                      ),
                    )
                  : null,
            ),
          ),
        ),
      );
}

// ── Model ────────────────────────────────────────────────────────────────────

class _Particle {
  _Particle(math.Random r) {
    reset(r, anywhere: true);
  }

  double angle = 0;
  double dist = 1; // multiples of the orb radius
  double speed = 0;
  double size = 1;
  double hue = 0;

  void reset(math.Random r, {bool anywhere = false, bool inner = false}) {
    angle = r.nextDouble() * math.pi * 2;
    dist = inner ? 0.95 + r.nextDouble() * 0.2 : (anywhere ? 1.1 + r.nextDouble() * 0.9 : 1.8 + r.nextDouble() * 0.3);
    speed = 0.4 + r.nextDouble() * 0.8;
    size = 0.8 + r.nextDouble() * 1.8;
    hue = r.nextDouble();
  }
}

class _OrbModel extends ChangeNotifier {
  final _rnd = math.Random(7);
  late final List<_Particle> particles = List.generate(64, (_) => _Particle(_rnd));

  /// The sphere's body and rim, drawn once for a size and pixel ratio
  /// (_SpherePainter): they do not change from frame to frame.
  ui.Image? _sphere;
  (Size, double)? _sphereFor;

  ui.Image sphereFor(Size size, double pixelRatio, ui.Image Function() draw) {
    final key = (size, pixelRatio);
    if (_sphere == null || _sphereFor != key) {
      _sphere?.dispose();
      _sphere = draw();
      _sphereFor = key;
    }
    return _sphere!;
  }

  @override
  void dispose() {
    _sphere?.dispose();
    _sphere = null;
    super.dispose();
  }

  ZenoOrbMode mode = ZenoOrbMode.waking;
  double level = 0;

  /// Seconds of animation so far.
  double t = 0;

  /// How much the orb is moving, 0..1, eased towards what the state and
  /// the microphone ask for so it never jumps.
  double energy = 0.2;

  /// Speed of the plasma's churn, eased the same way.
  double spin = 0.3;

  /// 0..1 per state, cross-faded, so colours change over a moment rather
  /// than a frame.
  final Map<ZenoOrbMode, double> mix = {for (final m in ZenoOrbMode.values) m: m == ZenoOrbMode.waking ? 1 : 0};

  /// Shockwaves in flight: seconds since each fired.
  final List<double> waves = [];

  /// Ripples thrown while speaking: seconds since each.
  final List<double> ripples = [];
  double _nextRipple = 0;

  /// 0..1: the rhythm Zeno's voice is drawn with. The app has no amplitude
  /// for the TTS audio, so this is a speech-like envelope - syllables at
  /// ~4-5 a second, phrases rising and falling - not a measurement.
  double voice = 0;

  /// The plasma's particles move; the halo has none to move.
  bool particlesOn = true;

  /// The halo's brightness and its waveform's, eased towards what the
  /// widget asks for so a pause or a caption fades them over a moment.
  double lit = 1, litTarget = 1;
  double waveShown = 1, waveTarget = 1;

  void shockwave() => waves.add(0);

  /// Reduced motion: one frame in the state's resting pose.
  void settle(double lvl) {
    level = lvl;
    energy = _targetEnergy(lvl);
    lit = litTarget;
    waveShown = waveTarget;
    for (final m in ZenoOrbMode.values) {
      mix[m] = m == mode ? 1 : 0;
    }
    notifyListeners();
  }

  double _targetEnergy(double lvl) => switch (mode) {
        ZenoOrbMode.waking => 0.25,
        ZenoOrbMode.listening => 0.28 + 0.9 * lvl.clamp(0.0, 1.0),
        ZenoOrbMode.thinking => 0.55,
        ZenoOrbMode.speaking => 0.35 + 0.6 * voice,
        ZenoOrbMode.error => 0.08,
      };

  void advance(double dt, double lvl) {
    t += dt;
    level = lvl;

    if (mode == ZenoOrbMode.speaking) {
      final syllables = (math.sin(t * math.pi * 2 * 4.6) * 0.5 + 0.5);
      final phrase = (math.sin(t * math.pi * 2 * 0.55) * 0.5 + 0.5);
      final grain = (math.sin(t * 37.0) * math.sin(t * 23.0)).abs();
      voice = (0.25 + 0.55 * syllables * (0.45 + 0.55 * phrase) + 0.2 * grain).clamp(0.0, 1.0);
    } else {
      voice *= 0.85;
    }

    final target = _targetEnergy(lvl);
    // Rises fast (a voice arriving), falls slower (so it doesn't flicker).
    final k = target > energy ? 14.0 : 4.0;
    energy += (target - energy) * (1 - math.exp(-k * dt));

    final spinTarget = switch (mode) {
      ZenoOrbMode.thinking => 2.4,
      ZenoOrbMode.speaking => 1.1,
      ZenoOrbMode.listening => 0.6 + level,
      ZenoOrbMode.waking => 1.6,
      ZenoOrbMode.error => 0.1,
    };
    spin += (spinTarget - spin) * (1 - math.exp(-3 * dt));

    for (final m in ZenoOrbMode.values) {
      final want = m == mode ? 1.0 : 0.0;
      mix[m] = mix[m]! + (want - mix[m]!) * (1 - math.exp(-6 * dt));
    }
    lit += (litTarget - lit) * (1 - math.exp(-4 * dt));
    waveShown += (waveTarget - waveShown) * (1 - math.exp(-5 * dt));

    for (final p in particlesOn ? particles : const <_Particle>[]) {
      switch (mode) {
        case ZenoOrbMode.listening:
        case ZenoOrbMode.waking:
          // Drawn in: the orb is taking the user's voice.
          p.dist -= dt * p.speed * (0.25 + 1.4 * level + (mode == ZenoOrbMode.waking ? 0.4 : 0));
          p.angle += dt * 0.25;
          if (p.dist < 0.92) p.reset(_rnd);
        case ZenoOrbMode.speaking:
          // Thrown out with the words.
          p.dist += dt * p.speed * (0.35 + 1.2 * voice);
          p.angle += dt * 0.15;
          if (p.dist > 2.2) p.reset(_rnd, inner: true);
        case ZenoOrbMode.thinking:
          // A swirl on a ring.
          p.angle += dt * p.speed * 2.6;
          p.dist += (1.35 + 0.15 * math.sin(p.hue * 20 + t) - p.dist) * (1 - math.exp(-2 * dt));
        case ZenoOrbMode.error:
          p.dist += dt * 0.05;
          if (p.dist > 2.2) p.reset(_rnd, inner: true);
      }
    }

    if (mode == ZenoOrbMode.speaking) {
      _nextRipple -= dt;
      if (_nextRipple <= 0 && voice > 0.55) {
        ripples.add(0);
        _nextRipple = 0.32;
      }
    }
    for (var i = 0; i < ripples.length; i++) {
      ripples[i] += dt;
    }
    ripples.removeWhere((r) => r > 1.6);
    for (var i = 0; i < waves.length; i++) {
      waves[i] += dt;
    }
    waves.removeWhere((w) => w > 1.2);

    notifyListeners();
  }
}

// ── Painting ─────────────────────────────────────────────────────────────────

class _Palette {
  const _Palette(this.a, this.b, this.c, this.core);
  final Color a;
  final Color b;
  final Color c;
  final Color core;

  static _Palette lerp(_Palette x, _Palette y, double t) => _Palette(
        Color.lerp(x.a, y.a, t)!,
        Color.lerp(x.b, y.b, t)!,
        Color.lerp(x.c, y.c, t)!,
        Color.lerp(x.core, y.core, t)!,
      );
}

const _palettes = <ZenoOrbMode, _Palette>{
  ZenoOrbMode.waking: _Palette(BrokaColors.neonPurple, BrokaColors.neonBlue, BrokaColors.neonCyan, Color(0xFFE9E3FF)),
  ZenoOrbMode.listening: _Palette(BrokaColors.neonBlue, BrokaColors.neonCyan, BrokaColors.neonPurple, Color(0xFFE6FBFF)),
  ZenoOrbMode.thinking: _Palette(BrokaColors.neonPurple, BrokaColors.neonPink, BrokaColors.neonBlue, Color(0xFFFFE8F6)),
  ZenoOrbMode.speaking: _Palette(BrokaColors.neonCyan, BrokaColors.neonPurple, BrokaColors.neonPink, Colors.white),
  ZenoOrbMode.error: _Palette(Color(0xFF7F1D1D), Color(0xFF4C1D95), Color(0xFF1E293B), Color(0xFFFCA5A5)),
};

class _OrbPainter extends CustomPainter {
  _OrbPainter(this.m) : super(repaint: m);
  final _OrbModel m;

  _Palette get _palette {
    var p = _palettes[ZenoOrbMode.waking]!;
    var total = 0.0;
    for (final mode in ZenoOrbMode.values) {
      final w = m.mix[mode]!;
      if (w <= 0.001) continue;
      total += w;
      p = _Palette.lerp(p, _palettes[mode]!, w / total);
    }
    return p;
  }

  @override
  void paint(Canvas canvas, Size size) {
    final c = size.center(Offset.zero);
    final full = size.shortestSide / 2;
    // The plasma's resting radius; everything else is measured from it.
    final r = full * 0.42 * (1 + 0.1 * m.energy + 0.06 * m.mix[ZenoOrbMode.speaking]! * m.voice);
    final pal = _palette;

    _aura(canvas, c, full, pal);
    _ripples(canvas, c, r, pal);
    _spectrum(canvas, c, r, pal);
    _particles(canvas, c, r, pal);
    _plasma(canvas, c, r, pal);
    _core(canvas, c, r, pal);
    _comet(canvas, c, r, pal);
    _waking(canvas, c, r, full, pal);
    _shockwaves(canvas, c, r, full, pal);
  }

  void _aura(Canvas canvas, Offset c, double full, _Palette pal) {
    final glow = 0.22 + 0.4 * m.energy;
    canvas.drawCircle(
      c,
      full,
      Paint()
        ..shader = RadialGradient(colors: [
          pal.a.withOpacity(glow * 0.55),
          pal.b.withOpacity(glow * 0.22),
          Colors.transparent,
        ], stops: const [0.0, 0.45, 1.0])
            .createShader(Rect.fromCircle(center: c, radius: full)),
    );
  }

  /// A closed blob: the circle of radius [r], each point pushed out by a
  /// sum of sines whose phases drift with time.
  Path _blob(Offset c, double r, double amp, double phase, int seed) {
    const n = 96;
    final path = Path();
    for (var i = 0; i <= n; i++) {
      final a = i / n * math.pi * 2;
      final wobble = math.sin(a * 3 + phase * 1.3 + seed) * 0.55 +
          math.sin(a * 5 - phase * 0.9 + seed * 2) * 0.3 +
          math.sin(a * 7 + phase * 1.7 + seed * 3) * 0.15;
      final rr = r * (1 + amp * wobble);
      final p = c + Offset(math.cos(a), math.sin(a)) * rr;
      if (i == 0) {
        path.moveTo(p.dx, p.dy);
      } else {
        path.lineTo(p.dx, p.dy);
      }
    }
    return path..close();
  }

  void _plasma(Canvas canvas, Offset c, double r, _Palette pal) {
    final phase = m.t * m.spin;
    final amp = 0.05 + 0.16 * m.energy + 0.12 * m.mix[ZenoOrbMode.thinking]!;
    final layers = [
      (pal.a, 1.12, 0, 0.55),
      (pal.b, 1.0, 1, 0.7),
      (pal.c, 0.9, 2, 0.75),
    ];
    for (final (color, scale, seed, alpha) in layers) {
      final rr = r * scale;
      final rect = Rect.fromCircle(center: c, radius: rr * 1.3);
      final paint = Paint()
        ..blendMode = BlendMode.plus
        ..shader = RadialGradient(
          center: Alignment(0.35 * math.cos(phase + seed), 0.35 * math.sin(phase * 0.8 + seed)),
          colors: [color.withOpacity(alpha), color.withOpacity(alpha * 0.35), Colors.transparent],
          stops: const [0.0, 0.62, 1.0],
        ).createShader(rect);
      if (seed == 0) paint.maskFilter = const MaskFilter.blur(BlurStyle.normal, 10);
      canvas.drawPath(_blob(c, rr, amp * (1 + seed * 0.2), phase * (1 + seed * 0.35), seed), paint);
    }
    // A thin bright rim on the middle layer, turning with it.
    canvas.drawPath(
      _blob(c, r, amp * 1.2, phase * 1.35, 1),
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.4
        ..shader = SweepGradient(
          colors: [Colors.transparent, pal.core.withOpacity(0.8), Colors.transparent],
          stops: const [0.0, 0.5, 1.0],
          transform: GradientRotation(phase * 2),
        ).createShader(Rect.fromCircle(center: c, radius: r * 1.3)),
    );
  }

  void _core(Canvas canvas, Offset c, double r, _Palette pal) {
    final rc = r * (0.38 + 0.14 * m.energy);
    canvas.drawCircle(
      c,
      rc,
      Paint()
        ..blendMode = BlendMode.plus
        ..shader = RadialGradient(colors: [
          pal.core.withOpacity(0.95),
          pal.core.withOpacity(0.25),
          Colors.transparent,
        ], stops: const [0.0, 0.45, 1.0])
            .createShader(Rect.fromCircle(center: c, radius: rc)),
    );
  }

  /// 72 bars round the orb. Listening: they follow the microphone, each at
  /// its own jittering height so it reads as a spectrum. Speaking: the
  /// speech rhythm. Otherwise: a low, slow wave.
  void _spectrum(Canvas canvas, Offset c, double r, _Palette pal) {
    const n = 72;
    final listen = m.mix[ZenoOrbMode.listening]!;
    final speak = m.mix[ZenoOrbMode.speaking]!;
    final base = r * 1.3;
    final paint = Paint()
      ..strokeCap = StrokeCap.round
      ..strokeWidth = 2.2;
    for (var i = 0; i < n; i++) {
      final a = i / n * math.pi * 2 - math.pi / 2;
      // Each bar on its own oscillator: a spectrum that moves, not a hash
      // that flickers every frame.
      final jitter = 0.5 + 0.5 * math.sin(m.t * (5 + (i * 7) % 11) + i * 1.7);
      final wave = math.sin(a * 4 + m.t * 3) * 0.5 + 0.5;
      final h = r *
          (0.03 +
              0.05 * wave * (1 - listen - speak).clamp(0.0, 1.0) +
              listen * m.level * (0.12 + 0.38 * jitter) +
              speak * m.voice * (0.1 + 0.3 * jitter * wave));
      final from = c + Offset(math.cos(a), math.sin(a)) * base;
      final to = c + Offset(math.cos(a), math.sin(a)) * (base + h);
      paint.color = Color.lerp(pal.b, pal.core, jitter * 0.5)!.withOpacity(0.35 + 0.55 * m.energy);
      canvas.drawLine(from, to, paint);
    }
  }

  void _particles(Canvas canvas, Offset c, double r, _Palette pal) {
    final paint = Paint();
    for (final p in m.particles) {
      final pos = c + Offset(math.cos(p.angle), math.sin(p.angle)) * (r * p.dist);
      // Fade near the orb's edge and at the far end of their travel.
      final fade = ((p.dist - 0.9) * 3).clamp(0.0, 1.0) * ((2.25 - p.dist) * 1.5).clamp(0.0, 1.0);
      if (fade <= 0) continue;
      paint.color = Color.lerp(pal.c, pal.core, p.hue)!.withOpacity(0.75 * fade);
      canvas.drawCircle(pos, p.size * (0.7 + 0.5 * m.energy), paint);
    }
  }

  void _comet(Canvas canvas, Offset c, double r, _Palette pal) {
    final think = m.mix[ZenoOrbMode.thinking]!;
    if (think < 0.02) return;
    final ring = r * 1.55;
    final rect = Rect.fromCircle(center: c, radius: ring);
    for (var k = 0; k < 2; k++) {
      final start = m.t * (3.2 + k * 1.3) * (k.isEven ? 1 : -1) + k * math.pi;
      const sweep = math.pi * 0.7;
      canvas.drawArc(
        rect,
        start,
        sweep,
        false,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeCap = StrokeCap.round
          ..strokeWidth = 3
          ..shader = SweepGradient(
            colors: [pal.core.withOpacity(0), pal.core.withOpacity(0.95 * think)],
            stops: const [0.0, sweep / (math.pi * 2)],
            transform: GradientRotation(start),
          ).createShader(rect),
      );
      final head = c + Offset(math.cos(start + sweep), math.sin(start + sweep)) * ring;
      canvas.drawCircle(head, 3.5, Paint()..color = Colors.white.withOpacity(think));
    }
  }

  void _ripples(Canvas canvas, Offset c, double r, _Palette pal) {
    for (final age in m.ripples) {
      final p = (age / 1.6).clamp(0.0, 1.0);
      canvas.drawCircle(
        c,
        r * (1.05 + 1.1 * Curves.easeOutCubic.transform(p)),
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2.5 * (1 - p) + 0.5
          ..color = pal.a.withOpacity(0.55 * (1 - p)),
      );
    }
  }

  /// Waking: three rings closing in on the orb.
  void _waking(Canvas canvas, Offset c, double r, double full, _Palette pal) {
    final wake = m.mix[ZenoOrbMode.waking]!;
    if (wake < 0.02) return;
    for (var i = 0; i < 3; i++) {
      final p = ((m.t * 0.9 + i / 3) % 1.0);
      final radius = full * 0.98 - (full * 0.98 - r * 1.1) * Curves.easeInCubic.transform(p);
      canvas.drawCircle(
        c,
        radius,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.6
          ..color = pal.c.withOpacity(0.5 * wake * math.sin(p * math.pi)),
      );
    }
  }

  void _shockwaves(Canvas canvas, Offset c, double r, double full, _Palette pal) {
    for (final age in m.waves) {
      final p = (age / 1.2).clamp(0.0, 1.0);
      final e = Curves.easeOutQuart.transform(p);
      canvas.drawCircle(
        c,
        r + (full * 1.1 - r) * e,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 10 * (1 - p) + 1
          ..color = pal.core.withOpacity(0.8 * (1 - p)),
      );
      canvas.drawCircle(
        c,
        r * (1 + 0.5 * (1 - p)),
        Paint()
          ..blendMode = BlendMode.plus
          ..color = pal.core.withOpacity(0.35 * (1 - p)),
      );
    }
  }

  @override
  bool shouldRepaint(_OrbPainter old) => old.m != m;
}

// ── The sphere: voice mode's orb ─────────────────────────────────────────────

/// A glass sphere of light, drawn to the reference the user sent
/// (2026-12-12, redrawn 2026-12-13 from how it looked on a phone): a dark,
/// almost clear body - the night shows through it, and white words read
/// well on it - whose light is all at its edge: a bright rim, blue at the
/// top and right, violet low on the left, a white glint on the upper right,
/// a soft bloom outside it and light gathering just inside it. Two long
/// arcs of light swing round it like a planet's rings, bright where they
/// pass in front and fading behind; a point of light travels along each.
/// Five thin waveform bars sit above the words, moving with the user's
/// voice and with Zeno's.
///
/// The body and its rim do not change from frame to frame, so they are
/// drawn once into an image ([_OrbModel.sphere]) - their blurs with them -
/// and each frame only draws that image, the rings and the bars.
///
/// The sphere is [ZenoOrb.sphereShare] of the canvas's half-width; the rings
/// reach almost to the canvas's edge.
class _SpherePainter extends CustomPainter {
  _SpherePainter(this.m, {required this.pixelRatio}) : super(repaint: m);
  final _OrbModel m;
  final double pixelRatio;

  static const _blue = BrokaColors.neonBlue;
  static const _violet = BrokaColors.neonPurple;
  static const _cyan = BrokaColors.neonCyan;
  static const _ice = Color(0xFFD6E6FF);
  static const _lilac = Color(0xFFC4B5FD);
  static const _indigo = Color(0xFF6D5DF6);

  double _w(ZenoOrbMode mode) => m.mix[mode]!;

  @override
  void paint(Canvas canvas, Size size) {
    final c = size.center(Offset.zero);
    final full = size.shortestSide / 2;
    final r = full * ZenoOrb.sphereShare;
    final t = m.t;
    final listen = _w(ZenoOrbMode.listening);
    final think = _w(ZenoOrbMode.thinking);
    final speak = _w(ZenoOrbMode.speaking);
    final err = _w(ZenoOrbMode.error);
    final level = m.level.clamp(0.0, 1.0);
    // How brightly it is lit: luminous at rest - it is the thing on screen
    // to talk to - brighter with a voice, low when paused.
    final glow = ((0.84 + 0.16 * listen * level + 0.14 * speak * m.voice + 0.08 * think) *
            (1 - 0.45 * err) *
            m.lit)
        .clamp(0.0, 1.0);

    final rings = _rings(t, think: think);
    // The rings' far sides, behind the body.
    for (final ring in rings) {
      _ring(canvas, c, r, ring, front: false, glow: glow);
    }

    final image = m.sphereFor(size, pixelRatio, () => _sphere(size, c, r));
    canvas.drawImageRect(
      image,
      Offset.zero & Size(image.width.toDouble(), image.height.toDouble()),
      Offset.zero & size,
      Paint()
        ..filterQuality = FilterQuality.medium
        ..color = Colors.white.withOpacity((0.55 + 0.45 * glow).clamp(0.0, 1.0)),
    );
    // A voice brightens the rim a little more: the image again, added.
    final lift = (0.25 * listen * level + 0.22 * speak * m.voice + 0.1 * think) * m.lit * (1 - err);
    if (lift > 0.01) {
      canvas.drawImageRect(
        image,
        Offset.zero & Size(image.width.toDouble(), image.height.toDouble()),
        Offset.zero & size,
        Paint()
          ..blendMode = BlendMode.plus
          ..color = Colors.white.withOpacity(lift.clamp(0.0, 1.0)),
      );
    }

    // The near sides, over it: faint across the body, where the words are,
    // bright beyond its edge.
    final rim = Rect.fromCircle(center: c, radius: r);
    canvas.save();
    canvas.clipPath(Path.combine(PathOperation.difference, Path()..addRect(Offset.zero & size), Path()..addOval(rim)));
    for (final ring in rings) {
      _ring(canvas, c, r, ring, front: true, glow: glow);
    }
    canvas.restore();
    canvas.save();
    canvas.clipPath(Path()..addOval(rim));
    for (final ring in rings) {
      _ring(canvas, c, r, ring, front: true, glow: glow * 0.28);
    }
    canvas.restore();
    for (final ring in rings) {
      _spark(canvas, c, r, ring, glow: glow);
    }

    _bars(canvas, c, r, listen: listen, think: think, speak: speak, err: err, level: level, t: t);
    _shockwaves(canvas, c, r, full);
  }

  // ── The body and rim, drawn once ───────────────────────────────────────────

  ui.Image _sphere(Size size, Offset c, double r) {
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder);
    canvas.scale(pixelRatio);
    final rect = Rect.fromCircle(center: c, radius: r);
    // Round the rim, brightest at the top right and the lower left.
    SweepGradient rimColours(double a, {double turn = -1.9}) => SweepGradient(
          colors: [
            _ice.withOpacity(a),
            _cyan.withOpacity(0.9 * a),
            _blue.withOpacity(0.8 * a),
            _indigo.withOpacity(0.75 * a),
            _violet.withOpacity(0.95 * a),
            _lilac.withOpacity(0.8 * a),
            _blue.withOpacity(0.85 * a),
            _ice.withOpacity(a),
          ],
          stops: const [0.0, 0.1, 0.26, 0.42, 0.58, 0.7, 0.86, 1.0],
          transform: GradientRotation(turn),
        );

    // The bloom outside the rim.
    canvas.drawCircle(
      c,
      r,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = r * 0.2
        ..maskFilter = MaskFilter.blur(BlurStyle.normal, r * 0.12)
        ..shader = rimColours(0.42).createShader(rect),
    );

    // The body: dark, nearly clear, a little lighter towards the top.
    canvas.save();
    canvas.clipPath(Path()..addOval(rect));
    canvas.drawRect(
      rect,
      Paint()
        ..shader = const RadialGradient(
          center: Alignment(0.1, -0.45),
          radius: 1.15,
          colors: [Color(0xF0141D52), Color(0xF20B1033), Color(0xF407091F), Color(0xF00A0A26)],
          stops: [0.0, 0.45, 0.82, 1.0],
        ).createShader(rect),
    );
    void haze(Offset at, double radius, Color color, double opacity) => canvas.drawCircle(
          at,
          radius,
          Paint()
            ..blendMode = BlendMode.plus
            ..shader = RadialGradient(colors: [color.withOpacity(opacity), Colors.transparent])
                .createShader(Rect.fromCircle(center: at, radius: radius)),
        );
    haze(c + Offset(0.12 * r, -0.62 * r), r * 0.9, _blue, 0.2);
    haze(c + Offset(-0.58 * r, 0.6 * r), r * 0.75, _violet, 0.24);
    haze(c + Offset(0.7 * r, 0.1 * r), r * 0.5, _cyan, 0.08);
    // Light gathering just inside the edge.
    canvas.drawCircle(
      c,
      r,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = r * 0.26
        ..blendMode = BlendMode.plus
        ..maskFilter = MaskFilter.blur(BlurStyle.normal, r * 0.09)
        ..shader = rimColours(0.4).createShader(rect),
    );
    canvas.restore();

    // The rim itself: a fine bright line, and a softer one round it.
    canvas.drawCircle(
      c,
      r,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 4
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 2.5)
        ..shader = rimColours(0.75).createShader(rect),
    );
    canvas.drawCircle(
      c,
      r,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.6
        ..shader = rimColours(1).createShader(rect),
    );
    // Light on glass: a glint on the upper right, and a softer one opposite.
    for (final (start, sweep, strength) in const [(-1.15, 0.75, 0.95), (2.55, 0.5, 0.45)]) {
      final arc = Rect.fromCircle(center: c, radius: r - 1);
      canvas.drawArc(
        arc,
        start,
        sweep,
        false,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2.8
          ..strokeCap = StrokeCap.round
          ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 1.2)
          ..shader = SweepGradient(
            colors: [Colors.transparent, Colors.white.withOpacity(strength), Colors.transparent],
            startAngle: start,
            endAngle: start + sweep,
            tileMode: TileMode.decal,
          ).createShader(arc),
      );
    }
    final picture = recorder.endRecording();
    final image = picture.toImageSync((size.width * pixelRatio).ceil(), (size.height * pixelRatio).ceil());
    picture.dispose();
    return image;
  }

  // ── Rings ──────────────────────────────────────────────────────────────────

  /// The two rings: long tilted ellipses round the sphere, swinging slowly.
  List<_Ring> _rings(double t, {required double think}) {
    final swing = t * 2 * math.pi;
    return [
      _Ring(
        tilt: -0.16 + 0.05 * math.sin(swing / 16),
        rx: 1.36,
        ry: 0.4 + 0.03 * math.sin(swing / 11),
        dy: 0.12,
        spark: swing / (10 - 3 * think),
        left: _violet,
        right: _cyan,
      ),
      _Ring(
        tilt: 0.3 + 0.05 * math.sin(swing / 19 + 1.3),
        rx: 1.26,
        ry: 0.3 + 0.025 * math.sin(swing / 13 + 0.6),
        dy: -0.04,
        spark: -swing / (14 - 4 * think) + 2.4,
        left: _blue,
        right: _lilac,
      ),
    ];
  }

  void _ring(Canvas canvas, Offset c, double r, _Ring ring, {required bool front, required double glow}) {
    canvas.save();
    canvas.translate(c.dx, c.dy + ring.dy * r);
    canvas.rotate(ring.tilt);
    final oval = Rect.fromCenter(center: Offset.zero, width: 2 * r * ring.rx, height: 2 * r * ring.ry);
    // Along the ring, by angle: brightest low on each side, where it comes
    // round in front, and fading towards the back.
    Shader along(double a) => SweepGradient(
          colors: [
            ring.right.withOpacity(0.7 * a),
            Color.lerp(ring.right, _ice, 0.5)!.withOpacity(a),
            _ice.withOpacity(0.55 * a),
            Color.lerp(ring.left, _ice, 0.3)!.withOpacity(a),
            ring.left.withOpacity(0.75 * a),
            ring.left.withOpacity(0.12 * a),
            ring.right.withOpacity(0.12 * a),
            ring.right.withOpacity(0.7 * a),
          ],
          stops: const [0.0, 0.1, 0.25, 0.4, 0.5, 0.68, 0.88, 1.0],
        ).createShader(oval);
    // Flutter's angles run clockwise from +x: 0..pi is the near half.
    final start = front ? 0.0 : math.pi;
    canvas.drawArc(
      oval,
      start,
      math.pi,
      false,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = front ? 9 : 5
        ..blendMode = BlendMode.plus
        ..shader = along((front ? 0.16 : 0.06) * glow),
    );
    canvas.drawArc(
      oval,
      start,
      math.pi,
      false,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = front ? 1.8 : 1.1
        ..blendMode = BlendMode.plus
        ..shader = along((front ? 1.0 : 0.4) * glow),
    );
    canvas.restore();
  }

  /// A point of light travelling round each ring, hidden while it passes
  /// behind the sphere.
  void _spark(Canvas canvas, Offset c, double r, _Ring ring, {required double glow}) {
    final a = ring.spark % (2 * math.pi);
    final local = Offset(math.cos(a) * r * ring.rx, math.sin(a) * r * ring.ry);
    final p = c + Offset(0, ring.dy * r) + _rotate(local, ring.tilt);
    final behind = a > math.pi;
    if (behind && (p - c).distance < r) return;
    // Brightest out at the sides, where the ring is seen edge on.
    final side = math.cos(a).abs();
    final strength = glow * (0.45 + 0.55 * side) * (behind ? 0.45 : 1);
    canvas.drawCircle(
      p,
      r * 0.1,
      Paint()
        ..blendMode = BlendMode.plus
        ..shader = RadialGradient(colors: [_ice.withOpacity(0.7 * strength), Colors.transparent])
            .createShader(Rect.fromCircle(center: p, radius: r * 0.1)),
    );
    final arm = r * 0.07 * (0.6 + 0.4 * side);
    final star = Paint()
      ..strokeWidth = 1.1
      ..strokeCap = StrokeCap.round
      ..blendMode = BlendMode.plus
      ..color = Colors.white.withOpacity(0.85 * strength);
    canvas.drawLine(p - Offset(arm, 0), p + Offset(arm, 0), star);
    canvas.drawLine(p - Offset(0, arm * 0.7), p + Offset(0, arm * 0.7), star);
    canvas.drawCircle(p, 1.6, Paint()..color = Colors.white.withOpacity(0.95 * strength));
  }

  static Offset _rotate(Offset o, double angle) {
    final cs = math.cos(angle), sn = math.sin(angle);
    return Offset(o.dx * cs - o.dy * sn, o.dx * sn + o.dy * cs);
  }

  // ── Waveform ───────────────────────────────────────────────────────────────

  /// Five thin rounded bars above the words, violet to blue: low and barely
  /// moving with nobody talking, moving with the microphone while the user
  /// speaks and with Zeno's speech rhythm while it does, a wave passing
  /// along them while it thinks.
  void _bars(
    Canvas canvas,
    Offset c,
    double r, {
    required double listen,
    required double think,
    required double speak,
    required double err,
    required double level,
    required double t,
  }) {
    final shown = m.waveShown.clamp(0.0, 1.0) * (0.55 + 0.45 * m.lit) * (1 - 0.5 * err);
    if (shown <= 0.01) return;
    const base = [0.36, 0.7, 1.0, 0.62, 0.32];
    final centre = c + Offset(0, -ZenoOrb.barsAt * r);
    final gap = r * 0.075;
    final width = math.max(2.5, r * 0.026);
    final tall = r * 0.27;
    final active = (listen * math.min(1.0, level * 1.5) + speak * m.voice + 0.45 * think).clamp(0.0, 1.0);
    for (var i = 0; i < 5; i++) {
      final idle = 0.55 + 0.1 * math.sin(t * 1.8 + i * 0.8);
      final live = 0.3 + 0.7 * (0.5 + 0.5 * math.sin(t * (6.5 + i * 1.3) + i * 1.7));
      final h = math.max(width, tall * base[i] * (idle + (live - idle) * active) * (1 - 0.5 * err));
      final x = centre.dx + (i - 2) * gap;
      final bar = RRect.fromRectAndRadius(
        Rect.fromCenter(center: Offset(x, centre.dy), width: width, height: h),
        Radius.circular(width / 2),
      );
      final color = Color.lerp(const Color(0xFF9F7AEA), _blue, i / 4)!;
      canvas.drawRRect(
        bar.inflate(width * 0.7),
        Paint()
          ..blendMode = BlendMode.plus
          ..color = color.withOpacity(0.12 * shown),
      );
      canvas.drawRRect(
        bar,
        Paint()
          ..shader = LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [Color.lerp(color, Colors.white, 0.3)!.withOpacity(shown), color.withOpacity(shown)],
          ).createShader(bar.outerRect),
      );
    }
  }

  /// An action taken: a ring of light leaves the orb.
  void _shockwaves(Canvas canvas, Offset c, double r, double full) {
    for (final age in m.waves) {
      final p = (age / 1.2).clamp(0.0, 1.0);
      final e = Curves.easeOutQuart.transform(p);
      canvas.drawCircle(
        c,
        r + (full - r) * e,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 4 * (1 - p) + 0.5
          ..blendMode = BlendMode.plus
          ..color = _ice.withOpacity(0.5 * (1 - p)),
      );
    }
  }

  @override
  bool shouldRepaint(_SpherePainter old) => old.m != m || old.pixelRatio != pixelRatio;
}

/// One of the sphere's rings: its tilt, its half-axes and offset in sphere
/// radii, where its point of light is, and its colours end to end.
class _Ring {
  const _Ring({
    required this.tilt,
    required this.rx,
    required this.ry,
    required this.dy,
    required this.spark,
    required this.left,
    required this.right,
  });

  final double tilt;
  final double rx;
  final double ry;
  final double dy;
  final double spark;
  final Color left;
  final Color right;
}
