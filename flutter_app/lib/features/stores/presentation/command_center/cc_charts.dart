// BROKA — the store command centre's charts.
//
// CcTrendChart is the interactive one: touch or drag along it and it reads
// out that day. The rules axis_line_chart.dart set for every BROKA chart
// still hold here, because they are about honesty, not looks:
//   * points sit at their DATE, not their index - a skipped day is a gap
//     in time, not a squeezed neighbour;
//   * straight segments, never a spline - a curve invents values between
//     measurements that were never taken;
//   * a day that was not measured (null) breaks the line; it is not drawn
//     as zero.
// It reuses that file's scale helpers (niceTicks, datePositions,
// dateTicks), so a store chart and a seller-dashboard chart put their
// ticks in the same places.
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../../theme/motion.dart';
import '../../../../widgets/axis_line_chart.dart'
    show AxisTick, dateTicks, datePositions, niceTicks, shortDate;
import 'cc_tokens.dart';

/// One day of a series. [value] null: not measured that day.
class CcSeriesPoint {
  const CcSeriesPoint(this.date, this.value);
  final DateTime date;
  final double? value;
}

class CcTrendChart extends StatefulWidget {
  const CcTrendChart({
    super.key,
    required this.points,
    required this.format,
    this.color = CcColors.blue,
    this.height = 180,
    this.yFloor = 0,
    this.minStep = 1,
    this.unit,
    this.semanticsLabel,
    this.emptyText = 'No data yet',
    this.onSelected,
    this.gradient,
  });

  final List<CcSeriesPoint> points;

  /// A value as the axis and the read-out write it.
  final String Function(double value) format;
  final Color color;
  final double height;

  /// Always on the y-axis (0 for counts, so a quiet week sits on the floor
  /// instead of being stretched to fill the chart).
  final double? yFloor;
  final double minStep;

  /// What a value counts, for the read-out: "visitors".
  final String? unit;

  /// What a screen reader hears instead of the drawing.
  final String? semanticsLabel;
  final String emptyText;

  /// The day under the finger, or null when it lifts the selection.
  final ValueChanged<CcSeriesPoint?>? onSelected;

  /// The line in these colours from the first day to the last (the brand's
  /// violet to blue, as the dashboard's own trend lines run); [color] when
  /// null.
  final List<Color>? gradient;

  @override
  State<CcTrendChart> createState() => _CcTrendChartState();
}

class _CcTrendChartState extends State<CcTrendChart> {
  int? _selected;

  @override
  void didUpdateWidget(CcTrendChart old) {
    super.didUpdateWidget(old);
    // A new period is a new series: whatever day was picked is gone.
    if (old.points.length != widget.points.length ||
        (old.points.isNotEmpty &&
            widget.points.isNotEmpty &&
            old.points.first.date != widget.points.first.date)) {
      _selected = null;
    }
  }

  List<CcSeriesPoint> get _sorted =>
      [...widget.points]..sort((a, b) => a.date.compareTo(b.date));

  void _pick(_ChartLayout layout, double dx, {bool toggle = false}) {
    final i = layout.nearest(dx);
    if (i == null) return;
    if (toggle && i == _selected) {
      setState(() => _selected = null);
      widget.onSelected?.call(null);
      return;
    }
    if (i == _selected) return;
    HapticFeedback.selectionClick();
    setState(() => _selected = i);
    widget.onSelected?.call(layout.points[i]);
  }

  @override
  Widget build(BuildContext context) {
    final points = _sorted;
    final measured = points.where((p) => p.value != null).length;
    if (measured == 0) {
      return SizedBox(
        height: widget.height,
        child: Center(child: Text(widget.emptyText, style: CcText.caption)),
      );
    }
    final signature = Object.hashAll([
      for (final p in points) ...[p.date.millisecondsSinceEpoch, p.value],
    ]);
    final ambient = CcMotionScope.ambientOf(context);
    // The day under the finger is said as well as drawn: a screen reader
    // hears the read-out the painter shows.
    final picked = _selected != null && _selected! < points.length ? points[_selected!] : null;
    final pickedValue = picked?.value;
    final readout = picked == null || pickedValue == null
        ? null
        : '${shortDate(picked.date)}: ${widget.format(pickedValue)}'
            '${widget.unit == null ? '' : ' ${widget.unit}'}';
    return Semantics(
      label: widget.semanticsLabel,
      value: readout,
      liveRegion: readout != null,
      excludeSemantics: widget.semanticsLabel != null,
      child: SizedBox(
        height: widget.height,
        child: LayoutBuilder(builder: (context, box) {
          final layout = _ChartLayout(
            size: Size(box.maxWidth, widget.height),
            points: points,
            yFloor: widget.yFloor,
            minStep: widget.minStep,
            format: widget.format,
            // A painter does not inherit the app's text style: the axis and
            // the read-out take the surrounding family themselves.
            fontFamily: DefaultTextStyle.of(context).style.fontFamily,
          );
          final selected = _selected != null && _selected! < points.length ? _selected : null;
          Widget paint(double t) => CustomPaint(
                size: Size(box.maxWidth, widget.height),
                painter: _TrendPainter(
                  layout: layout,
                  color: widget.color,
                  gradient: widget.gradient,
                  progress: t,
                  selected: selected,
                  format: widget.format,
                  unit: widget.unit,
                ),
              );
          return GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapDown: (d) => _pick(layout, d.localPosition.dx, toggle: true),
            onHorizontalDragStart: (d) => _pick(layout, d.localPosition.dx),
            onHorizontalDragUpdate: (d) => _pick(layout, d.localPosition.dx),
            child: ambient
                ? TweenAnimationBuilder<double>(
                    key: ValueKey(signature),
                    tween: Tween(begin: 0, end: 1),
                    duration: const Duration(milliseconds: 750),
                    curve: BrokaMotion.enter,
                    builder: (_, t, __) => paint(t),
                  )
                : paint(1),
          );
        }),
      ),
    );
  }
}

/// Where everything goes, worked out once per size and shared by the
/// painter and the touch handler, so a finger lands on the point it is
/// over.
class _ChartLayout {
  _ChartLayout({
    required Size size,
    required this.points,
    required double? yFloor,
    required double minStep,
    required String Function(double) format,
    String? fontFamily,
  }) : axis = _axisBase.copyWith(fontFamily: fontFamily) {
    final real = [for (final p in points) if (p.value != null) p.value!];
    var lo = real.reduce(math.min);
    var hi = real.reduce(math.max);
    if (yFloor != null) {
      lo = math.min(lo, yFloor);
      hi = math.max(hi, yFloor);
    }
    ticks = niceTicks(lo, hi, target: 3, minStep: minStep);
    this.lo = ticks.first;
    this.hi = ticks.last;
    yLabels = [
      for (final t in ticks)
        TextPainter(
          text: TextSpan(text: format(t), style: axis),
          textDirection: TextDirection.ltr,
        )..layout(),
    ];
    final left = yLabels.map((l) => l.width).reduce(math.max) + 10;
    plot = Rect.fromLTRB(left, 14, size.width - 8, size.height - 22);
    positions = datePositions([for (final p in points) p.date]);
    xTicks = dateTicks([for (final p in points) p.date], count: size.width < 300 ? 3 : 4);
  }

  static const _axisBase = TextStyle(color: CcColors.inkFaint, fontSize: 10, fontWeight: FontWeight.w600);

  /// The axis labels' style, in the screen's font.
  final TextStyle axis;
  final List<CcSeriesPoint> points;
  late final List<double> ticks;
  late final double lo;
  late final double hi;
  late final List<TextPainter> yLabels;
  late final Rect plot;
  late final List<double> positions;
  late final List<AxisTick> xTicks;

  double x(int i) => plot.left + plot.width * positions[i];
  double y(double v) => plot.bottom - plot.height * (v - lo) / (hi - lo == 0 ? 1 : hi - lo);

  /// The measured point nearest [dx].
  int? nearest(double dx) {
    int? best;
    var bestDistance = double.infinity;
    for (var i = 0; i < points.length; i++) {
      if (points[i].value == null) continue;
      final d = (x(i) - dx).abs();
      if (d < bestDistance) {
        best = i;
        bestDistance = d;
      }
    }
    return best;
  }
}

class _TrendPainter extends CustomPainter {
  _TrendPainter({
    required this.layout,
    required this.color,
    this.gradient,
    required this.progress,
    required this.selected,
    required this.format,
    required this.unit,
  });

  final _ChartLayout layout;
  final Color color;
  final List<Color>? gradient;
  final double progress;

  /// The line's colour at [x]: along the gradient, or the one colour.
  Color _at(double x) {
    final g = gradient;
    if (g == null || g.length < 2) return color;
    final plot = layout.plot;
    final t = plot.width <= 0 ? 0.0 : ((x - plot.left) / plot.width).clamp(0.0, 1.0);
    final scaled = t * (g.length - 1);
    final i = scaled.floor().clamp(0, g.length - 2);
    return Color.lerp(g[i], g[i + 1], scaled - i)!;
  }

  Shader _lineShader(Rect plot, {double opacity = 1}) {
    final g = gradient;
    final colors = g == null || g.length < 2 ? [color, Color.lerp(color, Colors.white, 0.4)!] : g;
    return LinearGradient(colors: [for (final c in colors) c.withOpacity(opacity)]).createShader(plot);
  }
  final int? selected;
  final String Function(double) format;
  final String? unit;

  @override
  void paint(Canvas canvas, Size size) {
    final l = layout;
    final plot = l.plot;

    // ── Grid and y values ────────────────────────────────────────────────
    for (var i = 0; i < l.ticks.length; i++) {
      final ty = l.y(l.ticks[i]);
      if (i == 0) {
        canvas.drawLine(Offset(plot.left, ty), Offset(plot.right, ty),
            Paint()..color = Colors.white.withOpacity(0.14)..strokeWidth = 1);
      } else {
        _dashed(canvas, Offset(plot.left, ty), Offset(plot.right, ty), Colors.white.withOpacity(0.07));
      }
      final lab = l.yLabels[i];
      lab.paint(canvas, Offset(plot.left - 8 - lab.width, ty - lab.height / 2));
    }

    // ── Dates ────────────────────────────────────────────────────────────
    for (final t in l.xTicks) {
      final tp = TextPainter(
        text: TextSpan(text: t.label, style: l.axis),
        textDirection: TextDirection.ltr,
      )..layout();
      final tx = plot.left + plot.width * t.position;
      final lx = (tx - tp.width / 2).clamp(0.0, size.width - tp.width);
      tp.paint(canvas, Offset(lx, plot.bottom + 7));
    }

    // ── The line, revealed left to right ─────────────────────────────────
    canvas.save();
    canvas.clipRect(Rect.fromLTRB(0, 0, plot.left + plot.width * progress + 6, size.height));
    final segments = <List<Offset>>[];
    var current = <Offset>[];
    for (var i = 0; i < l.points.length; i++) {
      final v = l.points[i].value;
      if (v == null) {
        if (current.isNotEmpty) segments.add(current);
        current = <Offset>[];
        continue;
      }
      current.add(Offset(l.x(i), l.y(v)));
    }
    if (current.isNotEmpty) segments.add(current);

    final top = gradient?.first ?? color;
    for (final seg in segments) {
      if (seg.length == 1) continue;
      final path = Path()..moveTo(seg.first.dx, seg.first.dy);
      for (final p in seg.skip(1)) {
        path.lineTo(p.dx, p.dy);
      }
      final area = Path.from(path)
        ..lineTo(seg.last.dx, plot.bottom)
        ..lineTo(seg.first.dx, plot.bottom)
        ..close();
      canvas.drawPath(
          area,
          Paint()
            ..shader = LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [top.withOpacity(0.32), top.withOpacity(0.08), top.withOpacity(0)],
              stops: const [0, 0.6, 1],
            ).createShader(plot));
      canvas.drawPath(
          path,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = 6
            ..strokeCap = StrokeCap.round
            ..strokeJoin = StrokeJoin.round
            ..shader = _lineShader(plot, opacity: 0.45)
            ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 5));
      canvas.drawPath(
          path,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = 2.4
            ..strokeCap = StrokeCap.round
            ..strokeJoin = StrokeJoin.round
            ..shader = _lineShader(plot));
    }
    final all = [for (final s in segments) ...s];
    if (all.length <= 31) {
      for (final p in all) {
        canvas.drawCircle(p, 3, Paint()..color = _at(p.dx));
        canvas.drawCircle(p, 1.5, Paint()..color = CcColors.panelBottom.withOpacity(1));
      }
    }
    canvas.restore();

    if (progress < 1 || all.isEmpty) return;

    // ── The day picked, or else the latest ───────────────────────────────
    final index = selected ?? _lastMeasured();
    if (index == null) return;
    final v = l.points[index].value!;
    final at = Offset(l.x(index), l.y(v));
    final dot = _at(at.dx);
    final guide = Paint()
      ..shader = LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [dot.withOpacity(0), dot.withOpacity(0.7)],
      ).createShader(Rect.fromLTRB(at.dx - 1, plot.top, at.dx + 1, plot.bottom))
      ..strokeWidth = selected == null ? 1 : 1.4;
    canvas.drawLine(Offset(at.dx, selected == null ? at.dy : plot.top), Offset(at.dx, plot.bottom), guide);
    canvas.drawCircle(at, 12, Paint()
      ..color = dot.withOpacity(0.22)
      ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 4));
    canvas.drawCircle(at, 6.5, Paint()..color = dot.withOpacity(0.35));
    canvas.drawCircle(at, 4.2, Paint()..color = dot);
    canvas.drawCircle(at, 1.9, Paint()..color = Colors.white);
    if (selected == null) return;

    // The read-out: the day, and its value in the metric's own words.
    final day = l.points[index].date;
    final title = TextPainter(
      text: TextSpan(text: shortDate(day), style: l.axis.copyWith(
          color: CcColors.inkMuted, fontSize: 10.5, fontWeight: FontWeight.w700)),
      textDirection: TextDirection.ltr,
    )..layout();
    final amount = TextPainter(
      text: TextSpan(
        text: unit == null ? format(v) : '${format(v)} $unit',
        style: CcText.figures(l.axis.copyWith(color: Colors.white, fontSize: 13, fontWeight: FontWeight.w800)),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    final w = math.max(title.width, amount.width) + 20;
    final h = title.height + amount.height + 14;
    final bx = (at.dx - w / 2).clamp(0.0, size.width - w);
    final above = at.dy - h - 14;
    final by = above < 0 ? at.dy + 14 : above;
    final box = RRect.fromRectAndRadius(Rect.fromLTWH(bx, by, w, h), const Radius.circular(10));
    canvas.drawRRect(box.shift(const Offset(0, 4)), Paint()
      ..color = Colors.black.withOpacity(0.45)
      ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 8));
    canvas.drawRRect(box, Paint()..color = const Color(0xFF111D35));
    canvas.drawRRect(box, Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1
      ..color = dot.withOpacity(0.6));
    title.paint(canvas, Offset(bx + 10, by + 6));
    amount.paint(canvas, Offset(bx + 10, by + 8 + title.height));
  }

  int? _lastMeasured() {
    for (var i = layout.points.length - 1; i >= 0; i--) {
      if (layout.points[i].value != null) return i;
    }
    return null;
  }

  void _dashed(Canvas canvas, Offset a, Offset b, Color c) {
    final p = Paint()..color = c..strokeWidth = 1;
    const dash = 3.0, gap = 4.0;
    for (var x = a.dx; x < b.dx; x += dash + gap) {
      canvas.drawLine(Offset(x, a.dy), Offset(math.min(x + dash, b.dx), a.dy), p);
    }
  }

  @override
  bool shouldRepaint(_TrendPainter old) =>
      old.progress != progress ||
      old.selected != selected ||
      old.layout != layout ||
      old.color != color ||
      !listEquals(old.gradient, gradient);
}

// ── Funnel ──────────────────────────────────────────────────────────────────

class CcFunnelStep {
  const CcFunnelStep({required this.label, required this.value, required this.icon, this.key});
  final String label;
  final int value;
  final IconData icon;
  final Key? key;
}

/// Stages one after another, each bar as long as its count against the
/// largest. Between two stages, [links] carries the server's own rate for
/// that step ("3 of 8 · 38%") - never one worked out here, because the
/// stages are counted when they happened, not as a cohort, and only the
/// server knows how its rates are defined.
class CcFunnel extends StatelessWidget {
  const CcFunnel({super.key, required this.steps, this.links = const []});

  final List<CcFunnelStep> steps;
  final List<String?> links;

  static const _colors = [CcColors.violet, CcColors.blue, Color(0xFF2FB5E8), CcColors.cyan, CcColors.success];

  @override
  Widget build(BuildContext context) {
    final top = steps.fold<int>(0, (m, s) => math.max(m, s.value));
    final ambient = CcMotionScope.ambientOf(context);
    return Column(children: [
      for (var i = 0; i < steps.length; i++) ...[
        KeyedSubtree(
          key: steps[i].key,
          child: _FunnelBar(
            step: steps[i],
            fraction: top == 0 ? 0 : steps[i].value / top,
            color: _colors[i % _colors.length],
            ambient: ambient,
          ),
        ),
        if (i < steps.length - 1)
          Padding(
            padding: const EdgeInsets.only(left: 13),
            child: SizedBox(
              height: 26,
              child: Row(children: [
                Container(width: 2, color: Colors.white.withOpacity(0.08)),
                const SizedBox(width: 18),
                if (i < links.length && links[i] != null) ...[
                  const Icon(Icons.subdirectory_arrow_right_rounded, size: 14, color: CcColors.inkFaint),
                  const SizedBox(width: 4),
                  Flexible(
                    child: Text(links[i]!,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: CcText.figures(CcText.micro.copyWith(color: CcColors.inkSoft))),
                  ),
                ],
              ]),
            ),
          ),
      ],
    ]);
  }
}

class _FunnelBar extends StatelessWidget {
  const _FunnelBar({required this.step, required this.fraction, required this.color, required this.ambient});
  final CcFunnelStep step;
  final double fraction;
  final Color color;
  final bool ambient;

  @override
  Widget build(BuildContext context) {
    Widget bar(double t) => LayoutBuilder(builder: (context, box) {
          final w = math.max(6.0, box.maxWidth * t);
          return Stack(children: [
            Container(
              height: 8,
              decoration: BoxDecoration(
                color: Colors.white.withOpacity(0.05),
                borderRadius: BorderRadius.circular(4),
              ),
            ),
            Container(
              width: fraction == 0 ? 6 : w,
              height: 8,
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(4),
                gradient: LinearGradient(colors: [color.withOpacity(0.7), color]),
                boxShadow: [BoxShadow(color: color.withOpacity(0.4), blurRadius: 8)],
              ),
            ),
          ]);
        });
    return Row(children: [
      Container(
        width: 28,
        height: 28,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: color.withOpacity(0.16),
          border: Border.all(color: color.withOpacity(0.45)),
        ),
        child: Icon(step.icon, size: 15, color: Color.lerp(color, Colors.white, 0.35)),
      ),
      const SizedBox(width: 12),
      Expanded(
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            Expanded(
              child: Text(step.label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: CcText.bodyStrong.copyWith(fontSize: 13)),
            ),
            const SizedBox(width: 8),
            Text('${step.value}', style: CcText.metricSmall.copyWith(fontSize: 16)),
          ]),
          const SizedBox(height: 6),
          ambient
              ? TweenAnimationBuilder<double>(
                  tween: Tween(begin: 0, end: fraction),
                  duration: const Duration(milliseconds: 800),
                  curve: BrokaMotion.enter,
                  builder: (_, t, __) => bar(t),
                )
              : bar(fraction),
        ]),
      ),
    ]);
  }
}

// ── Shares of a whole ───────────────────────────────────────────────────────

/// Where something came from, biggest first: label, a bar of its share,
/// and the count itself.
class CcShareBars extends StatelessWidget {
  const CcShareBars({super.key, required this.items});
  final List<({String label, int value, IconData icon, Color color})> items;

  @override
  Widget build(BuildContext context) {
    final total = items.fold<int>(0, (s, e) => s + e.value);
    final ambient = CcMotionScope.ambientOf(context);
    return Column(children: [
      for (final e in items)
        Padding(
          padding: const EdgeInsets.only(bottom: 12),
          child: Row(children: [
            Icon(e.icon, size: 16, color: e.color),
            const SizedBox(width: 8),
            SizedBox(
              width: 92,
              child: Text(e.label, maxLines: 1, overflow: TextOverflow.ellipsis,
                  style: CcText.bodyStrong.copyWith(fontSize: 12.5)),
            ),
            Expanded(
              child: ambient
                  ? TweenAnimationBuilder<double>(
                      tween: Tween(begin: 0, end: total == 0 ? 0 : e.value / total),
                      duration: const Duration(milliseconds: 700),
                      curve: BrokaMotion.enter,
                      builder: (_, t, __) => _bar(t, e.color),
                    )
                  : _bar(total == 0 ? 0 : e.value / total, e.color),
            ),
            SizedBox(
              width: 64,
              child: Text(
                '${e.value} · ${total == 0 ? 0 : (e.value * 100 / total).round()}%',
                textAlign: TextAlign.right,
                style: CcText.figures(CcText.micro.copyWith(color: CcColors.inkSoft)),
              ),
            ),
          ]),
        ),
    ]);
  }

  Widget _bar(double t, Color color) => LayoutBuilder(
        builder: (context, box) => Stack(children: [
          Container(
            height: 6,
            decoration: BoxDecoration(
              color: Colors.white.withOpacity(0.05),
              borderRadius: BorderRadius.circular(3),
            ),
          ),
          Container(
            width: box.maxWidth * t,
            height: 6,
            decoration: BoxDecoration(
              color: color,
              borderRadius: BorderRadius.circular(3),
              boxShadow: [BoxShadow(color: color.withOpacity(0.45), blurRadius: 6)],
            ),
          ),
        ]),
      );
}
