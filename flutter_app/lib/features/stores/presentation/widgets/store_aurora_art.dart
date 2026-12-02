// BROKA — the store page's aurora, still.
//
// Glowing orbs of two given colours and BROKA's violet and blue, with a
// scatter of stars. The Seller Dashboard's store card draws it in the
// store's category colours when the store has no picture; My Store's hero
// draws it in violet and blue, so the dashboard stays in BROKA's colours
// whatever the category (an Electronics store's cyan read as another app).
import 'package:flutter/material.dart';

import '../../../../main.dart' show BrokaColors;

class StoreAuroraPainter extends CustomPainter {
  StoreAuroraPainter(this.colors);

  /// The two outer orbs: the store's category gradient
  /// (CategoryVisuals.gradientFor) or BROKA's violet and blue.
  final List<Color> colors;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width, h = size.height;
    canvas.drawRect(Offset.zero & size, Paint()..color = const Color(0xFF0B0820));
    for (final (color, x, y, r) in [
      (colors.first, 0.12, 0.2, 0.55),
      (BrokaColors.neonPurple, 0.8, 0.1, 0.6),
      (BrokaColors.neonBlue, 0.65, 1.0, 0.5),
      (colors.last, 0.3, 1.0, 0.35),
    ]) {
      final center = Offset(x * w, y * h);
      final radius = r * w;
      canvas.drawCircle(
        center,
        radius,
        Paint()
          ..shader = RadialGradient(colors: [color.withOpacity(0.78), color.withOpacity(0)])
              .createShader(Rect.fromCircle(center: center, radius: radius)),
      );
    }
    final star = Paint()..color = Colors.white.withOpacity(0.55);
    var seed = 7;
    for (var i = 0; i < 26; i++) {
      // A fixed scatter (a tiny LCG), the same on every paint.
      seed = (seed * 1103515245 + 12345) & 0x7fffffff;
      final x = (seed % 1000) / 1000 * w;
      seed = (seed * 1103515245 + 12345) & 0x7fffffff;
      final y = (seed % 1000) / 1000 * h;
      canvas.drawCircle(Offset(x, y), i.isEven ? 0.9 : 1.4, star);
    }
  }

  @override
  bool shouldRepaint(StoreAuroraPainter oldDelegate) =>
      oldDelegate.colors != colors;
}
