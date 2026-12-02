// BROKA — the store command centre's components.
//
// Every surface, label, chip and button the five My Store destinations
// draw, built from cc_tokens.dart. A destination composes these; it does
// not decorate its own containers. Three rules they all keep:
//
//   * Tappable means feedback. A press dims and settles 2% smaller
//     (CcPressable), a selection clicks, and nothing tappable is smaller
//     than 44dp in its short side.
//   * A number is either real or a dash. CcMetric shows '–' for a value
//     that has not loaded; a zero is only ever a counted zero.
//   * Motion is optional. Count-ups and pulses follow CcMotionScope, so
//     tests and reduce-motion get the final frame at once.
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../../theme/motion.dart';
import '../../../../widgets/motion_widgets.dart' show ShimmerBox;
import 'cc_tokens.dart';

// ── Surfaces ────────────────────────────────────────────────────────────────

/// A tappable surface: ink ripple, a small settle while pressed, and a
/// selection click. Used under every panel, tile and row that opens
/// something, so they all answer a finger the same way.
class CcPressable extends StatefulWidget {
  const CcPressable({
    super.key,
    required this.child,
    required this.onTap,
    this.radius = CcRadius.lg,
    this.haptic = true,
    this.semanticLabel,
  });

  final Widget child;
  final VoidCallback? onTap;
  final double radius;
  final bool haptic;
  final String? semanticLabel;

  @override
  State<CcPressable> createState() => _CcPressableState();
}

class _CcPressableState extends State<CcPressable> {
  bool _down = false;

  @override
  Widget build(BuildContext context) {
    final radius = BorderRadius.circular(widget.radius);
    final onTap = widget.onTap;
    // The settle is inside the ink, not around it: a transform at the top
    // of a tappable is skipped by hit testing (RenderTransform never adds
    // itself), so a test - or an accessibility tool - looking for the
    // widget it tapped would not find it on the path.
    final content = BrokaMotion.reduced(context)
        ? widget.child
        : AnimatedScale(
            scale: _down ? 0.98 : 1,
            duration: BrokaMotion.instant,
            curve: BrokaMotion.enter,
            child: widget.child,
          );
    Widget child = Material(
      type: MaterialType.transparency,
      child: InkWell(
        borderRadius: radius,
        onTap: onTap == null
            ? null
            : () {
                if (widget.haptic) HapticFeedback.selectionClick();
                onTap();
              },
        onHighlightChanged: (down) {
          if (mounted && down != _down) setState(() => _down = down);
        },
        splashColor: CcColors.violet.withOpacity(0.12),
        highlightColor: Colors.white.withOpacity(0.03),
        child: content,
      ),
    );
    if (widget.semanticLabel != null) {
      child = Semantics(button: true, label: widget.semanticLabel, child: child);
    }
    return child;
  }
}

/// The panel every section sits on: glass over the constellation, a
/// hairline edge, and - with a [tone] - lit from its top-left corner in
/// that tone's colour.
class CcPanel extends StatelessWidget {
  const CcPanel({
    super.key,
    required this.child,
    this.padding = CcSpace.panel,
    this.tone,
    this.toneStrength = 1,
    this.accent,
    this.onTap,
    this.radius = CcRadius.lg,
    this.glow = false,
    this.borderColor,
    this.clip = false,
  });

  final Widget child;
  final EdgeInsetsGeometry padding;
  final CcTone? tone;
  final double toneStrength;

  /// A colour of its own instead of a tone's.
  final Color? accent;
  final VoidCallback? onTap;
  final double radius;

  /// The one panel per screen that leads: a full edge in its light and the
  /// store card's glow around it (violet unless [accent] or [tone] says
  /// otherwise).
  final bool glow;
  final Color? borderColor;

  /// Cut the content to the panel's corners (a banner picture at the top).
  final bool clip;

  @override
  Widget build(BuildContext context) {
    final light = accent ?? tone?.color;
    final lead = light ?? CcColors.violet;
    final shape = BorderRadius.circular(radius);
    Widget content = Padding(padding: padding, child: child);
    if (onTap != null) content = CcPressable(onTap: onTap, radius: radius, child: content);
    if (clip) content = ClipRRect(borderRadius: shape, child: content);
    return CustomPaint(
      // The edge is painted over the content, so a banner's picture runs
      // under it rather than past it.
      foregroundPainter: _EdgePainter(
        radius: radius,
        width: glow ? 1.3 : 1,
        color: borderColor ?? (glow ? lead.withOpacity(0.45) : null),
        gradient: borderColor != null || glow
            ? null
            : CcGradients.edge(lead, strength: light == null ? 0.75 : toneStrength),
      ),
      child: DecoratedBox(
        decoration: BoxDecoration(
          gradient: light == null
              ? CcGradients.panel
              : CcGradients.tinted(light, strength: toneStrength * (glow ? 0.7 : 1)),
          borderRadius: shape,
          boxShadow: glow ? CcShadows.glow(lead, below: CcColors.blue) : null,
        ),
        child: content,
      ),
    );
  }
}

/// A rounded edge in one colour or a gradient, drawn inside the bounds.
class _EdgePainter extends CustomPainter {
  _EdgePainter({required this.radius, required this.width, this.color, this.gradient});

  final double radius;
  final double width;
  final Color? color;
  final Gradient? gradient;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = width;
    final g = gradient;
    if (g != null) {
      paint.shader = g.createShader(rect);
    } else {
      paint.color = color ?? CcColors.hairline;
    }
    canvas.drawRRect(
        RRect.fromRectAndRadius(rect.deflate(width / 2), Radius.circular(math.max(0, radius - width / 2))),
        paint);
  }

  @override
  bool shouldRepaint(_EdgePainter old) =>
      old.radius != radius || old.width != width || old.color != color || old.gradient != gradient;
}

/// A tile inside a panel: a KPI, a quick action.
class CcTile extends StatelessWidget {
  const CcTile({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(12),
    this.onTap,
    this.tone,
    this.selected = false,
    this.onCanvas = false,
    this.borderColor,
  });

  final Widget child;
  final EdgeInsetsGeometry padding;
  final VoidCallback? onTap;
  final CcTone? tone;
  final bool selected;

  /// Straight on the page, not inside a panel: the card's surface. A well
  /// there would read as a hole in the page.
  final bool onCanvas;

  /// An edge of its own: a KPI's colour.
  final Color? borderColor;

  @override
  Widget build(BuildContext context) {
    final t = tone;
    final content = Padding(padding: padding, child: child);
    return AnimatedContainer(
      duration: BrokaMotion.of(context, BrokaMotion.quick),
      curve: BrokaMotion.enter,
      decoration: BoxDecoration(
        color: selected && t != null ? t.fill(1.2) : (onCanvas ? CcColors.raised : CcColors.well),
        borderRadius: BorderRadius.circular(CcRadius.md),
        border: Border.all(
            color: selected && t != null ? t.border() : (borderColor ?? CcColors.hairline)),
      ),
      child: onTap == null ? content : CcPressable(onTap: onTap, radius: CcRadius.md, child: content),
    );
  }
}

// ── Text blocks ─────────────────────────────────────────────────────────────

/// A section's heading: an eyebrow saying what kind of thing follows, a
/// title, and what to do with it on the right.
class CcSectionHeader extends StatelessWidget {
  const CcSectionHeader({
    super.key,
    required this.title,
    this.eyebrow,
    this.subtitle,
    this.trailing,
    this.padding = const EdgeInsets.only(bottom: CcSpace.x3, left: 2, right: 2),
  });

  final String title;
  final String? eyebrow;
  final String? subtitle;
  final Widget? trailing;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) => Padding(
        padding: padding,
        child: Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              if (eyebrow != null) ...[
                Text(eyebrow!.toUpperCase(), style: CcText.eyebrow),
                const SizedBox(height: 4),
              ],
              Text(title, style: CcText.title),
              if (subtitle != null) ...[
                const SizedBox(height: 2),
                Text(subtitle!, style: CcText.caption),
              ],
            ]),
          ),
          if (trailing != null) ...[const SizedBox(width: CcSpace.x2), trailing!],
        ]),
      );
}

/// An eyebrow on its own, between groups inside a panel.
class CcEyebrow extends StatelessWidget {
  const CcEyebrow(this.text, {super.key, this.trailing});
  final String text;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) => Padding(
        // Inset like a group's title, so every section heading starts on
        // the same line.
        padding: const EdgeInsets.only(bottom: CcSpace.x2, left: 4),
        child: Row(children: [
          Expanded(child: Text(text.toUpperCase(), style: CcText.eyebrow)),
          if (trailing != null) trailing!,
        ]),
      );
}

/// Words in a gradient with their own soft light: the app's signature for
/// a title or a name (ZoneGlowText, the store card's name), without
/// ZoneGlowText's capitals - the words stay as written.
class CcGradientText extends StatelessWidget {
  const CcGradientText(
    this.text, {
    super.key,
    required this.style,
    this.colors = CcGradients.titleInk,
    this.glow,
    this.maxLines = 1,
    this.textKey,
  });

  final String text;
  final TextStyle style;
  final List<Color> colors;

  /// The light around the letters; none when null.
  final Color? glow;
  final int maxLines;

  /// The inner Text's key, for finding the words themselves.
  final Key? textKey;

  @override
  Widget build(BuildContext context) => ShaderMask(
        blendMode: BlendMode.srcIn,
        shaderCallback: (bounds) => LinearGradient(colors: colors).createShader(bounds),
        child: Text(
          text,
          key: textKey,
          maxLines: maxLines,
          overflow: TextOverflow.ellipsis,
          style: style.copyWith(
            color: Colors.white,
            // srcIn keeps any pixel with alpha, so the shadows come out as a
            // glow in the gradient's own colours, not a dark drop shadow.
            // Soft and close: stronger, the light of a long name merged into
            // a pale box behind it.
            shadows: glow == null ? null : [Shadow(color: glow!.withOpacity(0.5), blurRadius: 12)],
          ),
        ),
      );
}

/// A smoked-glass pill over a picture: a store's category, its status, its
/// link on a banner (the store card's).
class CcGlass extends StatelessWidget {
  const CcGlass({super.key, required this.child, this.padding = const EdgeInsets.symmetric(horizontal: 9, vertical: 4)});
  final Widget child;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) => Container(
        padding: padding,
        decoration: BoxDecoration(
          color: Colors.black.withOpacity(0.45),
          borderRadius: BorderRadius.circular(CcRadius.pill),
          border: Border.all(color: Colors.white.withOpacity(0.18)),
        ),
        child: child,
      );
}

// ── Small marks ─────────────────────────────────────────────────────────────

/// An icon on a tinted rounded square - how every row says what it is
/// about at a glance.
class CcIconBadge extends StatelessWidget {
  const CcIconBadge({
    super.key,
    required this.icon,
    this.tone = CcTone.brand,
    this.size = 40,
    this.color,
  });

  final IconData icon;
  final CcTone tone;
  final double size;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final c = color ?? tone.color;
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(size * 0.32),
        gradient: LinearGradient(
          colors: [c.withOpacity(0.26), c.withOpacity(0.10)],
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
        ),
        border: Border.all(color: c.withOpacity(0.32)),
      ),
      child: Icon(icon, size: size * 0.5, color: color ?? tone.ink),
    );
  }
}

/// A status in a pill: "Open", "Hidden", "In a deal".
class CcBadge extends StatelessWidget {
  const CcBadge({
    super.key,
    required this.label,
    this.tone = CcTone.neutral,
    this.icon,
    this.dot = false,
    this.dense = false,
  });

  final String label;
  final CcTone tone;
  final IconData? icon;
  final bool dot;
  final bool dense;

  @override
  Widget build(BuildContext context) => Container(
        padding: EdgeInsets.symmetric(horizontal: dense ? 7 : 9, vertical: dense ? 2 : 3.5),
        decoration: BoxDecoration(
          color: tone.fill(),
          borderRadius: BorderRadius.circular(CcRadius.pill),
          border: Border.all(color: tone.border()),
        ),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          if (dot) ...[
            Container(
              width: 6,
              height: 6,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: tone.color,
                boxShadow: [BoxShadow(color: tone.color.withOpacity(0.7), blurRadius: 5)],
              ),
            ),
            const SizedBox(width: 5),
          ] else if (icon != null) ...[
            Icon(icon, size: dense ? 11 : 12.5, color: tone.ink),
            const SizedBox(width: 4),
          ],
          Flexible(
            child: Text(label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                    color: tone.ink, fontSize: dense ? 10.5 : 11.5, fontWeight: FontWeight.w700)),
          ),
        ]),
      );
}

/// A period-over-period change: "+50%", "−20%", "New", or nothing at all
/// when there is no earlier period to compare with. A jump from zero is
/// "New", never "+100%" (StoreKpi.isNew).
class CcDelta extends StatelessWidget {
  const CcDelta({
    super.key,
    required this.changePercent,
    this.isNew = false,
    this.higherIsBetter = true,
    this.suffix,
  });

  final double? changePercent;
  final bool isNew;
  final bool higherIsBetter;

  /// "vs previous 7 days": said once, beside the headline figure.
  final String? suffix;

  @override
  Widget build(BuildContext context) {
    final change = changePercent;
    if (!isNew && change == null) return const SizedBox.shrink();
    final String text;
    final CcTone tone;
    IconData? icon;
    if (isNew) {
      text = 'New';
      tone = CcTone.info;
      icon = Icons.auto_awesome_rounded;
    } else if (change!.abs() < 0.5) {
      text = '0%';
      tone = CcTone.neutral;
      icon = Icons.trending_flat_rounded;
    } else {
      final up = change > 0;
      final good = up == higherIsBetter;
      text = '${up ? '+' : '−'}${change.abs().toStringAsFixed(0)}%';
      tone = good ? CcTone.success : CcTone.danger;
      icon = up ? Icons.arrow_upward_rounded : Icons.arrow_downward_rounded;
    }
    final spoken = isNew
        ? 'new this period'
        : change!.abs() < 0.5
            ? 'unchanged from the previous period'
            : '${change > 0 ? 'up' : 'down'} ${change.abs().toStringAsFixed(0)} percent '
                'on the previous period';
    // Everything here may shrink: a delta sits in tiles a third of a
    // narrow phone wide, and must clip before it overflows.
    return Semantics(
      label: spoken,
      excludeSemantics: true,
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        Flexible(
          child: Container(
            padding: const EdgeInsets.fromLTRB(5, 2, 7, 2),
            decoration: BoxDecoration(
              color: tone.fill(),
              borderRadius: BorderRadius.circular(CcRadius.pill),
            ),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              Icon(icon, size: 11, color: tone.ink),
              const SizedBox(width: 2),
              Flexible(
                child: Text(text,
                    maxLines: 1,
                    softWrap: false,
                    overflow: TextOverflow.clip,
                    style: CcText.figures(
                        TextStyle(color: tone.ink, fontSize: 11, fontWeight: FontWeight.w800))),
              ),
            ]),
          ),
        ),
        if (suffix != null) ...[
          const SizedBox(width: 6),
          Flexible(child: Text(suffix!, maxLines: 1, overflow: TextOverflow.ellipsis, style: CcText.micro)),
        ],
      ]),
    );
  }
}

/// A counted number. Counts up when it first arrives and moves to a new
/// value when one lands (ambient motion only); '–' until there is one.
class CcMetric extends StatelessWidget {
  const CcMetric({
    super.key,
    required this.value,
    this.style = CcText.metric,
    this.format,
    this.placeholder = '–',
  });

  final num? value;
  final TextStyle style;
  final String Function(num value)? format;
  final String placeholder;

  String _text(num v) => format?.call(v) ?? (v is int ? '$v' : v.toStringAsFixed(1));

  @override
  Widget build(BuildContext context) {
    final v = value;
    if (v == null) return Text(placeholder, maxLines: 1, style: style);
    if (!CcMotionScope.ambientOf(context)) {
      return Text(_text(v), maxLines: 1, overflow: TextOverflow.ellipsis, style: style);
    }
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: 0, end: v.toDouble()),
      duration: const Duration(milliseconds: 650),
      curve: BrokaMotion.enter,
      builder: (_, t, __) => Text(
        _text(v is int ? t.round() : t),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: style,
      ),
    );
  }
}

/// A light that breathes while something is live (people on the store
/// right now), and holds still otherwise or when motion is off.
class CcLiveDot extends StatefulWidget {
  const CcLiveDot({super.key, this.color = CcColors.success, this.live = true, this.size = 8});
  final Color color;
  final bool live;
  final double size;

  @override
  State<CcLiveDot> createState() => _CcLiveDotState();
}

class _CcLiveDotState extends State<CcLiveDot> with SingleTickerProviderStateMixin {
  AnimationController? _pulse;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _sync();
  }

  @override
  void didUpdateWidget(CcLiveDot old) {
    super.didUpdateWidget(old);
    _sync();
  }

  void _sync() {
    final run = widget.live && CcMotionScope.ambientOf(context);
    if (run) {
      (_pulse ??= AnimationController(vsync: this, duration: const Duration(milliseconds: 1600)))
          .repeat();
    } else {
      _pulse?.stop();
    }
  }

  @override
  void dispose() {
    _pulse?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.size;
    final dot = Container(
      width: s,
      height: s,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: widget.live ? widget.color : CcColors.inkFaint,
        boxShadow: widget.live ? [BoxShadow(color: widget.color.withOpacity(0.8), blurRadius: 6)] : null,
      ),
    );
    final pulse = _pulse;
    return SizedBox.square(
      dimension: s * 2.4,
      child: Stack(alignment: Alignment.center, children: [
        if (pulse != null && pulse.isAnimating)
          AnimatedBuilder(
            animation: pulse,
            builder: (_, __) => Container(
              width: s + s * 1.4 * pulse.value,
              height: s + s * 1.4 * pulse.value,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: widget.color.withOpacity(0.35 * (1 - pulse.value)),
              ),
            ),
          ),
        dot,
      ]),
    );
  }
}

// ── Data tiles ──────────────────────────────────────────────────────────────

/// One KPI: what it counts, the number, and how it moved.
class CcStatTile extends StatelessWidget {
  const CcStatTile({
    super.key,
    required this.icon,
    required this.label,
    required this.value,
    this.valueText,
    this.delta,
    this.footnote,
    this.onTap,
    this.tone = CcTone.info,
    this.spark,
    this.dense = false,
  });

  final IconData icon;
  final String label;
  final num? value;

  /// Shown instead of [value] - a rate or a time.
  final String? valueText;
  final Widget? delta;
  final String? footnote;
  final VoidCallback? onTap;
  final CcTone tone;

  /// The metric's own daily series, when it has one, drawn faintly behind.
  final List<double>? spark;
  final bool dense;

  @override
  Widget build(BuildContext context) {
    final values = spark;
    // A well edged in the metric's colour: the Seller Dashboard store
    // card's figures, and its Live Metrics cards.
    return CcTile(
      onTap: onTap,
      borderColor: tone.color.withOpacity(0.35),
      padding: EdgeInsets.fromLTRB(12, dense ? 10 : 12, 10, dense ? 10 : 12),
      child: Stack(children: [
        // The metric's own days, small in the corner: the shape of the
        // period, never competing with the number.
        if (values != null && values.length > 1)
          Positioned(
            right: 0,
            top: dense ? 24 : 28,
            width: dense ? 40 : 56,
            height: dense ? 20 : 26,
            child: IgnorePointer(
              child: CustomPaint(painter: _SparkPainter(values, tone.color)),
            ),
          ),
        Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
          Row(children: [
            Icon(icon, size: 15, color: tone.ink),
            const SizedBox(width: 6),
            // Shrunk to fit rather than cut: three across a 360dp phone, the
            // app's serif made "Interested" read "Intere...".
            Expanded(
              child: FittedBox(
                fit: BoxFit.scaleDown,
                alignment: AlignmentDirectional.centerStart,
                child: Text(label, maxLines: 1, softWrap: false, style: CcText.micro),
              ),
            ),
            if (onTap != null)
              const Icon(Icons.chevron_right_rounded, size: 15, color: CcColors.inkFaint),
          ]),
          SizedBox(height: dense ? 6 : 8),
          valueText != null
              ? Text(valueText!, maxLines: 1, overflow: TextOverflow.ellipsis,
                  style: dense ? CcText.metricSmall : CcText.metric)
              : CcMetric(value: value, style: dense ? CcText.metricSmall : CcText.metric),
          if (delta != null) ...[const SizedBox(height: 6), delta!],
          if (footnote != null) ...[
            const SizedBox(height: 4),
            Text(footnote!,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: CcText.micro.copyWith(color: CcColors.inkFaint, fontSize: 10.5)),
          ],
        ]),
      ]),
    );
  }
}

/// A daily series as a faint line under a tile's figures.
class _SparkPainter extends CustomPainter {
  _SparkPainter(this.values, this.color);
  final List<double> values;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final hi = values.reduce(math.max);
    if (hi <= 0) return;
    final step = size.width / (values.length - 1);
    final path = Path();
    for (var i = 0; i < values.length; i++) {
      final p = Offset(i * step, size.height - size.height * 0.85 * (values[i] / hi));
      i == 0 ? path.moveTo(p.dx, p.dy) : path.lineTo(p.dx, p.dy);
    }
    final fill = Path.from(path)
      ..lineTo(size.width, size.height)
      ..lineTo(0, size.height)
      ..close();
    canvas.drawPath(
        fill,
        Paint()
          ..shader = LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [color.withOpacity(0.16), color.withOpacity(0)],
          ).createShader(Offset.zero & size));
    canvas.drawPath(
        path,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.5
          ..strokeJoin = StrokeJoin.round
          ..strokeCap = StrokeCap.round
          ..color = color.withOpacity(0.8));
  }

  @override
  bool shouldRepaint(_SparkPainter old) => old.values != values || old.color != color;
}

/// A meter for a part of a whole: a component of the rating, a share of
/// the visitors. Fills in from the left when it first shows.
class CcMeter extends StatelessWidget {
  const CcMeter({super.key, required this.value, this.color = CcColors.violet, this.height = 6});
  final double value;
  final Color color;
  final double height;

  @override
  Widget build(BuildContext context) {
    final v = value.isNaN ? 0.0 : value.clamp(0.0, 1.0);
    Widget bar(double t) => LayoutBuilder(builder: (context, box) {
          return Container(
            height: height,
            decoration: BoxDecoration(
              color: Colors.white.withOpacity(0.06),
              borderRadius: BorderRadius.circular(height),
            ),
            alignment: Alignment.centerLeft,
            child: Container(
              width: box.maxWidth * t,
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(height),
                gradient: LinearGradient(colors: [color.withOpacity(0.75), Color.lerp(color, Colors.white, 0.25)!]),
                boxShadow: t > 0 ? [BoxShadow(color: color.withOpacity(0.45), blurRadius: 6)] : null,
              ),
            ),
          );
        });
    if (!CcMotionScope.ambientOf(context)) return bar(v);
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: 0, end: v),
      duration: const Duration(milliseconds: 700),
      curve: BrokaMotion.enter,
      builder: (_, t, __) => bar(t),
    );
  }
}

/// A ring around a figure: the store rating out of ten.
class CcRing extends StatelessWidget {
  const CcRing({
    super.key,
    required this.value,
    required this.child,
    this.size = 88,
    this.stroke = 7,
    this.colors = const [CcColors.violet, CcColors.cyan],
  });

  /// 0..1, or null for "not rated": an empty track, never a guessed arc.
  final double? value;
  final Widget child;
  final double size;
  final double stroke;
  final List<Color> colors;

  @override
  Widget build(BuildContext context) {
    final v = value?.clamp(0.0, 1.0);
    Widget ring(double t) => CustomPaint(
          painter: _RingPainter(t, stroke, colors),
          child: SizedBox.square(dimension: size, child: Center(child: child)),
        );
    if (v == null || !CcMotionScope.ambientOf(context)) return ring(v ?? 0);
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: 0, end: v),
      duration: const Duration(milliseconds: 900),
      curve: BrokaMotion.enter,
      builder: (_, t, __) => ring(t),
    );
  }
}

class _RingPainter extends CustomPainter {
  _RingPainter(this.value, this.stroke, this.colors);
  final double value;
  final double stroke;
  final List<Color> colors;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = (Offset.zero & size).deflate(stroke / 2 + 1);
    canvas.drawArc(rect, 0, math.pi * 2, false, Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = stroke
      ..color = Colors.white.withOpacity(0.07));
    if (value <= 0) return;
    final sweep = math.pi * 2 * value;
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = stroke
      ..strokeCap = StrokeCap.round
      ..shader = SweepGradient(
        colors: [...colors, colors.first],
        transform: const GradientRotation(-math.pi / 2),
      ).createShader(rect);
    canvas.drawArc(rect, -math.pi / 2, sweep, false, Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = stroke + 5
      ..strokeCap = StrokeCap.round
      ..color = colors.last.withOpacity(0.22)
      ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 5));
    canvas.drawArc(rect, -math.pi / 2, sweep, false, paint);
  }

  @override
  bool shouldRepaint(_RingPainter old) => old.value != value;
}

// ── Controls ────────────────────────────────────────────────────────────────

enum CcButtonKind { primary, secondary, tonal, ghost, danger }

/// The one button. Primary is the brand gradient and is used once per
/// view; secondary is glass; tonal takes a tone; ghost is a link.
class CcButton extends StatelessWidget {
  const CcButton({
    super.key,
    required this.label,
    required this.onPressed,
    this.icon,
    this.kind = CcButtonKind.primary,
    this.tone = CcTone.brand,
    this.expand = false,
    this.compact = false,
    this.busy = false,
  });

  final String label;
  final VoidCallback? onPressed;
  final IconData? icon;
  final CcButtonKind kind;

  /// For [CcButtonKind.tonal].
  final CcTone tone;
  final bool expand;
  final bool compact;
  final bool busy;

  @override
  Widget build(BuildContext context) {
    final enabled = onPressed != null && !busy;
    final (Gradient? gradient, Color? fill, Color fg, Color border) = switch (kind) {
      CcButtonKind.primary => (CcGradients.brand, null, Colors.white, Colors.transparent),
      // The store card's square actions: the card's surface, a violet edge.
      CcButtonKind.secondary => (null, CcColors.raised, CcColors.ink, CcColors.violet.withOpacity(0.32)),
      CcButtonKind.tonal => (null, tone.fill(1.1), tone.ink, tone.border(0.8)),
      CcButtonKind.ghost => (null, Colors.transparent, CcColors.violetInk, Colors.transparent),
      CcButtonKind.danger => (null, CcTone.danger.fill(), CcColors.dangerInk, CcTone.danger.border()),
    };
    final height = compact ? 40.0 : 48.0;
    final radius = BorderRadius.circular(compact ? 12 : 14);
    final content = Row(
      mainAxisSize: expand ? MainAxisSize.max : MainAxisSize.min,
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        if (busy)
          SizedBox(
            width: 16,
            height: 16,
            child: CircularProgressIndicator(strokeWidth: 2, color: fg),
          )
        else if (icon != null)
          Icon(icon, size: compact ? 17 : 19, color: fg),
        if (busy || icon != null) const SizedBox(width: 8),
        Flexible(
          child: Text(label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: CcText.button.copyWith(color: fg, fontSize: compact ? 13 : 14)),
        ),
      ],
    );
    return Semantics(
      button: true,
      enabled: enabled,
      child: AnimatedOpacity(
        duration: BrokaMotion.of(context, BrokaMotion.quick),
        opacity: enabled || busy ? 1 : 0.45,
        child: Container(
          constraints: BoxConstraints(minHeight: height),
          decoration: BoxDecoration(
            gradient: gradient,
            color: fill,
            borderRadius: radius,
            border: Border.all(color: border),
            boxShadow: kind == CcButtonKind.primary && enabled ? CcShadows.button(CcColors.violet) : null,
          ),
          child: CcPressable(
            onTap: enabled ? onPressed : null,
            radius: compact ? 12 : 14,
            child: Padding(
              padding: EdgeInsets.symmetric(horizontal: compact ? 12 : 16, vertical: 8),
              child: Center(widthFactor: 1, heightFactor: 1, child: content),
            ),
          ),
        ),
      ),
    );
  }
}

/// A filter chip with its count: what a list is narrowed to.
class CcChip extends StatelessWidget {
  const CcChip({
    super.key,
    required this.label,
    required this.selected,
    required this.onTap,
    this.count,
    this.tone = CcTone.brand,
    this.dot = false,
    this.icon,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;
  final int? count;
  final CcTone tone;

  /// A dot in the tone's colour, for chips that stand for a state.
  final bool dot;
  final IconData? icon;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      selected: selected,
      child: AnimatedContainer(
        duration: BrokaMotion.of(context, BrokaMotion.quick),
        curve: BrokaMotion.enter,
        constraints: const BoxConstraints(minHeight: 38),
        // Home's chip language: the card's surface, and the chosen one in
        // the brand gradient. A state's own colour stays on its dot.
        decoration: BoxDecoration(
          color: selected ? null : CcColors.raised,
          gradient: selected ? CcGradients.brand : null,
          borderRadius: BorderRadius.circular(CcRadius.pill),
          border: Border.all(color: selected ? Colors.white.withOpacity(0.16) : CcColors.hairline),
          boxShadow: selected ? CcShadows.selected : null,
        ),
        child: CcPressable(
          onTap: onTap,
          radius: CcRadius.pill,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 8),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              if (dot) ...[
                Container(
                  width: 7,
                  height: 7,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: tone.color,
                    // On the gradient a dot needs a rim to stay its colour.
                    border: selected ? Border.all(color: Colors.white.withOpacity(0.85), width: 1) : null,
                  ),
                ),
                const SizedBox(width: 7),
              ] else if (icon != null) ...[
                Icon(icon, size: 15, color: selected ? Colors.white : CcColors.inkMuted),
                const SizedBox(width: 6),
              ],
              Text(label,
                  style: TextStyle(
                      color: selected ? Colors.white : CcColors.inkSoft,
                      fontSize: 12.5,
                      fontWeight: selected ? FontWeight.w800 : FontWeight.w600)),
              if (count != null) ...[
                const SizedBox(width: 7),
                Text('$count',
                    style: CcText.figures(TextStyle(
                        color: selected ? Colors.white.withOpacity(0.85) : CcColors.inkMuted,
                        fontSize: 12,
                        fontWeight: FontWeight.w800))),
              ],
            ]),
          ),
        ),
      ),
    );
  }
}

/// A segmented control: one of a few periods or views. The selected
/// segment carries the brand gradient, which slides between segments.
class CcSegmented<T> extends StatelessWidget {
  const CcSegmented({
    super.key,
    required this.segments,
    required this.selected,
    required this.onChanged,
  });

  final List<({T value, String label, Key? key})> segments;
  final T selected;
  final ValueChanged<T> onChanged;

  @override
  Widget build(BuildContext context) {
    final index = math.max(0, segments.indexWhere((s) => s.value == selected));
    return Container(
      height: 38,
      padding: const EdgeInsets.all(3),
      // The Seller Dashboard's tab switcher: the card's surface, and the
      // selected segment in the brand gradient with its blue light.
      decoration: BoxDecoration(
        color: CcColors.raised,
        borderRadius: BorderRadius.circular(CcRadius.pill),
        border: Border.all(color: CcColors.hairline),
      ),
      child: LayoutBuilder(builder: (context, box) {
        final w = box.maxWidth / segments.length;
        return Stack(children: [
          AnimatedPositioned(
            duration: BrokaMotion.of(context, BrokaMotion.standard),
            curve: BrokaMotion.enter,
            left: index * w,
            top: 0,
            bottom: 0,
            width: w,
            child: Container(
              decoration: BoxDecoration(
                gradient: CcGradients.brand,
                borderRadius: BorderRadius.circular(CcRadius.pill),
                boxShadow: CcShadows.selected,
              ),
            ),
          ),
          Row(children: [
            for (var i = 0; i < segments.length; i++)
              Expanded(
                child: KeyedSubtree(
                  key: segments[i].key,
                  child: Semantics(
                    button: true,
                    selected: i == index,
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: () {
                        if (segments[i].value == selected) return;
                        HapticFeedback.selectionClick();
                        onChanged(segments[i].value);
                      },
                      child: Center(
                        child: AnimatedDefaultTextStyle(
                          duration: BrokaMotion.of(context, BrokaMotion.quick),
                          // Merged, so the segment keeps the screen's font.
                          style: DefaultTextStyle.of(context).style.merge(TextStyle(
                            color: i == index ? Colors.white : CcColors.inkMuted,
                            fontSize: 12.5,
                            fontWeight: i == index ? FontWeight.w800 : FontWeight.w600,
                          )),
                          child: Text(segments[i].label, maxLines: 1),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
          ]),
        ]);
      }),
    );
  }
}

// ── Rows ────────────────────────────────────────────────────────────────────

/// Something that needs the owner: what it is, why, and the way to it.
/// The action centre and Zeno's panel are made of these.
class CcActionRow extends StatelessWidget {
  const CcActionRow({
    super.key,
    required this.icon,
    required this.title,
    this.body,
    this.tone = CcTone.warning,
    this.actionLabel,
    this.onTap,
    this.padding = const EdgeInsets.symmetric(vertical: 10, horizontal: 4),
  });

  final IconData icon;
  final String title;
  final String? body;
  final CcTone tone;

  /// Said on the right instead of a chevron: "Pay", "Open".
  final String? actionLabel;
  final VoidCallback? onTap;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    final row = Padding(
      padding: padding,
      child: Row(crossAxisAlignment: CrossAxisAlignment.center, children: [
        CcIconBadge(icon: icon, tone: tone, size: 38),
        const SizedBox(width: 12),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(title, style: CcText.titleSmall.copyWith(fontSize: 14)),
            if (body != null) ...[
              const SizedBox(height: 2),
              Text(body!, style: CcText.caption.copyWith(color: CcColors.inkSoft, fontSize: 12.5)),
            ],
          ]),
        ),
        if (onTap != null) ...[
          const SizedBox(width: 8),
          if (actionLabel != null)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              decoration: BoxDecoration(
                color: tone.fill(),
                borderRadius: BorderRadius.circular(CcRadius.pill),
                border: Border.all(color: tone.border(0.8)),
              ),
              child: Text(actionLabel!,
                  style: TextStyle(color: tone.ink, fontSize: 12, fontWeight: FontWeight.w800)),
            )
          else
            const Icon(Icons.chevron_right_rounded, color: CcColors.inkMuted),
        ],
      ]),
    );
    return onTap == null ? row : CcPressable(onTap: onTap, radius: CcRadius.md, child: row);
  }
}

/// A settings row: what it is, its current value, and what tapping does.
class CcListRow extends StatelessWidget {
  const CcListRow({
    super.key,
    required this.icon,
    required this.title,
    this.value,
    this.valueMissing = false,
    this.detail,
    this.trailing,
    this.onTap,
    this.tone = CcTone.brand,
  });

  final IconData icon;
  final String title;
  final String? value;

  /// A quieter line under the value: what it means.
  final String? detail;

  /// The value is a "not set": said quietly, not as a fact.
  final bool valueMissing;
  final Widget? trailing;
  final VoidCallback? onTap;
  final CcTone tone;

  @override
  Widget build(BuildContext context) {
    final row = ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 60),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 10, 10, 10),
        child: Row(children: [
          CcIconBadge(icon: icon, tone: tone, size: 34),
          const SizedBox(width: 12),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
              Text(title, style: CcText.caption.copyWith(color: CcColors.inkMuted)),
              if (value != null) ...[
                const SizedBox(height: 2),
                Text(value!,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: valueMissing
                        ? CcText.body.copyWith(color: CcColors.inkFaint, fontStyle: FontStyle.italic)
                        : CcText.bodyStrong.copyWith(fontSize: 14, fontWeight: FontWeight.w600)),
              ],
              if (detail != null) ...[
                const SizedBox(height: 2),
                Text(detail!, maxLines: 3, overflow: TextOverflow.ellipsis, style: CcText.caption),
              ],
            ]),
          ),
          const SizedBox(width: 6),
          trailing ??
              (onTap != null
                  ? const Icon(Icons.chevron_right_rounded, color: CcColors.inkMuted)
                  : const SizedBox.shrink()),
        ]),
      ),
    );
    return onTap == null ? row : CcPressable(onTap: onTap, radius: CcRadius.md, child: row);
  }
}

/// Rows that belong together, in one panel with dividers between them.
class CcGroup extends StatelessWidget {
  const CcGroup({super.key, required this.children, this.title, this.subtitle, this.tone});
  final List<Widget> children;
  final String? title;
  final String? subtitle;
  final CcTone? tone;

  @override
  Widget build(BuildContext context) => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        if (title != null)
          Padding(
            padding: const EdgeInsets.only(left: 4, bottom: 8),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(title!.toUpperCase(), style: CcText.eyebrow),
              if (subtitle != null) ...[
                const SizedBox(height: 3),
                Text(subtitle!, style: CcText.caption),
              ],
            ]),
          ),
        CcPanel(
          tone: tone,
          padding: EdgeInsets.zero,
          child: ClipRRect(
            borderRadius: BorderRadius.circular(CcRadius.lg),
            child: Column(children: [
              for (var i = 0; i < children.length; i++) ...[
                if (i > 0) const Divider(height: 1, thickness: 1, indent: 60, color: CcColors.hairline),
                children[i],
              ],
            ]),
          ),
        ),
      ]);
}

/// A sentence that matters and must not read as a footnote: a payment
/// notice, a "this is not revenue".
class CcNotice extends StatelessWidget {
  const CcNotice({
    super.key,
    required this.text,
    this.icon = Icons.info_outline_rounded,
    this.tone = CcTone.neutral,
    this.action,
    this.title,
  });

  final String text;
  final String? title;
  final IconData icon;
  final CcTone tone;
  final Widget? action;

  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.fromLTRB(12, 11, 12, 11),
        decoration: BoxDecoration(
          color: tone == CcTone.neutral ? CcColors.sunken : tone.fill(0.8),
          borderRadius: BorderRadius.circular(CcRadius.md),
          border: Border.all(color: tone == CcTone.neutral ? CcColors.hairline : tone.border(0.8)),
        ),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Padding(
            padding: const EdgeInsets.only(top: 1),
            child: Icon(icon, size: 16, color: tone.ink),
          ),
          const SizedBox(width: 9),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              if (title != null) ...[
                Text(title!, style: CcText.bodyStrong.copyWith(fontSize: 13.5)),
                const SizedBox(height: 3),
              ],
              Text(text, style: CcText.caption.copyWith(color: CcColors.inkSoft, height: 1.45)),
              if (action != null) ...[const SizedBox(height: 6), action!],
            ]),
          ),
        ]),
      );
}

// ── States ──────────────────────────────────────────────────────────────────

/// Nothing to show, said as what it means and what to do next.
class CcEmptyState extends StatelessWidget {
  const CcEmptyState({
    super.key,
    required this.icon,
    required this.title,
    this.body,
    this.actions = const [],
    this.tone = CcTone.brand,
    this.compact = false,
  });

  final IconData icon;
  final String title;
  final String? body;
  final List<Widget> actions;
  final CcTone tone;
  final bool compact;

  @override
  Widget build(BuildContext context) => CcPanel(
        padding: EdgeInsets.symmetric(horizontal: 20, vertical: compact ? 18 : 26),
        child: Column(children: [
          Container(
            width: compact ? 52 : 64,
            height: compact ? 52 : 64,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              gradient: RadialGradient(colors: [tone.color.withOpacity(0.30), tone.color.withOpacity(0.04)]),
              border: Border.all(color: tone.color.withOpacity(0.35)),
            ),
            child: Icon(icon, color: tone.ink, size: compact ? 24 : 28),
          ),
          SizedBox(height: compact ? 10 : 14),
          Text(title, textAlign: TextAlign.center, style: CcText.titleSmall),
          if (body != null) ...[
            const SizedBox(height: 6),
            Text(body!, textAlign: TextAlign.center, style: CcText.body.copyWith(fontSize: 13)),
          ],
          if (actions.isNotEmpty) ...[
            const SizedBox(height: 16),
            Wrap(alignment: WrapAlignment.center, spacing: 10, runSpacing: 10, children: actions),
          ],
        ]),
      );
}

/// The shape of what is loading, in place of a spinner.
class CcSkeleton extends StatelessWidget {
  const CcSkeleton({super.key, this.lines = 3, this.height = 120});
  final int lines;
  final double height;

  @override
  Widget build(BuildContext context) => CcPanel(
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          const ShimmerBox(width: 120, height: 12),
          const SizedBox(height: 14),
          ShimmerBox(height: height, radius: const BorderRadius.all(Radius.circular(14))),
          for (var i = 0; i < lines; i++) ...[
            const SizedBox(height: 10),
            ShimmerBox(width: i.isEven ? 220 : 160, height: 10),
          ],
        ]),
      );
}

// ── Sheets ──────────────────────────────────────────────────────────────────

/// Opens a bottom sheet on the command centre's surface: a handle, the
/// panel gradient and a hairline top edge, rising with the standard curve.
Future<T?> showCcSheet<T>({
  required BuildContext context,
  required WidgetBuilder builder,
  bool scrollControlled = true,
}) =>
    showModalBottomSheet<T>(
      context: context,
      isScrollControlled: scrollControlled,
      useSafeArea: true,
      backgroundColor: Colors.transparent,
      barrierColor: Colors.black.withOpacity(0.6),
      builder: (context) => CcSheetSurface(child: builder(context)),
    );

class CcSheetSurface extends StatelessWidget {
  const CcSheetSurface({super.key, required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) => Container(
        decoration: const BoxDecoration(
          gradient: LinearGradient(
            colors: [Color(0xFF111D35), Color(0xFF0A1220)],
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
          ),
          borderRadius: BorderRadius.vertical(top: Radius.circular(CcRadius.xl)),
          // The store card's violet edge along the top, and its light.
          border: Border(top: BorderSide(color: Color(0x738B5CF6), width: 1.2)),
          boxShadow: [BoxShadow(color: Color(0x298B5CF6), blurRadius: 28)],
        ),
        child: Material(
          type: MaterialType.transparency,
          child: SafeArea(
            top: false,
            child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              const SizedBox(height: 10),
              Center(
                child: Container(
                  width: 40,
                  height: 4,
                  decoration: BoxDecoration(
                    color: Colors.white.withOpacity(0.18),
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ),
              Flexible(child: child),
            ]),
          ),
        ),
      );
}
