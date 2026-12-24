// The store home's category banner carousel: the web shop's hero slides
// (web/src/components/HeroCarousel.tsx), rebuilt for the app. It swipes
// sideways, advances by itself every 4.5 seconds, pauses while a finger is
// on it, and keeps still when the phone asks for less motion.
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../domain/store_hero.dart';

class StoreHeroCarousel extends StatefulWidget {
  const StoreHeroCarousel({
    super.key,
    required this.slides,
    this.autoAdvance = true,
  });

  final List<StoreHeroSlide> slides;

  /// Tests can hold the slides still; the screen leaves it on.
  final bool autoAdvance;

  @override
  State<StoreHeroCarousel> createState() => _StoreHeroCarouselState();
}

class _StoreHeroCarouselState extends State<StoreHeroCarousel> {
  static const _advanceEvery = Duration(milliseconds: 4500);
  static const _slideFor = Duration(milliseconds: 680);

  final _pages = PageController();
  Timer? _timer;
  int _page = 0;
  bool _dragging = false;
  bool _reducedMotion = false;
  bool _started = false;

  int get _count => widget.slides.length;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final reduced = MediaQuery.disableAnimationsOf(context);
    if (!_started || reduced != _reducedMotion) {
      _started = true;
      _reducedMotion = reduced;
      _schedule();
    }
  }

  @override
  void didUpdateWidget(covariant StoreHeroCarousel old) {
    super.didUpdateWidget(old);
    if (old.slides.length != widget.slides.length) {
      _page = _count == 0 ? 0 : _page.clamp(0, _count - 1);
      _schedule();
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    _pages.dispose();
    super.dispose();
  }

  /// A repeating timer, not a ticker: a ticker keeps requesting frames and
  /// would stop `pumpAndSettle` in every store test from ever settling.
  void _schedule() {
    _timer?.cancel();
    _timer = null;
    if (!widget.autoAdvance || _reducedMotion || _count < 2) return;
    _timer = Timer.periodic(_advanceEvery, (_) {
      if (!mounted || _dragging || !_pages.hasClients) return;
      _goTo((_page + 1) % _count);
    });
  }

  void _goTo(int index) {
    if (_count < 2 || !_pages.hasClients) return;
    final next = index % _count;
    _pages.animateToPage(next, duration: _slideFor, curve: Curves.easeOutCubic);
  }

  @override
  Widget build(BuildContext context) {
    if (_count == 0) return const SizedBox.shrink();
    // The web card is 2:1 on a phone, capped at 175px high, and 2.2:1 up to
    // 260px on a wide screen.
    final screen = MediaQuery.sizeOf(context);
    final wide = screen.width > 860;
    final available = screen.width - 32;
    final height = math.min(available / (wide ? 2.2 : 2.0), wide ? 260.0 : 175.0);
    final active = _page.clamp(0, _count - 1);
    final slide = widget.slides[active];

    return Padding(
      key: const Key('store-hero-carousel'),
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
      child: SizedBox(
        height: height,
        child: Container(
          // Gradient rim + soft aurora halo so the banner reads as a lit
          // storefront card against the bright constellation.
          padding: const EdgeInsets.all(1.2),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(21),
            gradient: const LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: [Color(0xAA8B5CF6), Color(0x553B82F6), Color(0x9922D3EE)],
            ),
            boxShadow: const [
              BoxShadow(color: Color(0x408B5CF6), blurRadius: 26, spreadRadius: -4,
                  offset: Offset(0, 8)),
            ],
          ),
          child: ClipRRect(
          borderRadius: BorderRadius.circular(19.8),
          child: Stack(fit: StackFit.expand, children: [
            const ColoredBox(color: Color(0xFF060913)),
            Listener(
              onPointerDown: (_) => _dragging = true,
              onPointerUp: (_) => _dragging = false,
              onPointerCancel: (_) => _dragging = false,
              child: PageView.builder(
                key: const Key('store-hero-pages'),
                controller: _pages,
                scrollDirection: Axis.horizontal,
                itemCount: _count,
                onPageChanged: (i) => setState(() => _page = i),
                itemBuilder: (_, i) => Image.asset(
                  widget.slides[i].assetPath,
                  key: Key('store-hero-slide-$i'),
                  fit: BoxFit.cover,
                  alignment: Alignment.center,
                  errorBuilder: (_, __, ___) => const SizedBox.shrink(),
                ),
              ),
            ),
            // The web shop's faint violet edge around the card.
            IgnorePointer(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(20),
                  border: Border.all(
                    color: const Color(0xFFA898FF).withOpacity(0.22),
                  ),
                ),
              ),
            ),
            Positioned(
              top: 12,
              left: 12,
              child: IgnorePointer(
                child: Container(
                  key: const Key('store-hero-label'),
                  constraints: const BoxConstraints(maxWidth: 260),
                  padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 5),
                  decoration: BoxDecoration(
                    color: const Color(0x9E060913),
                    borderRadius: BorderRadius.circular(999),
                    border: Border.all(color: const Color(0x668B5CF6)),
                  ),
                  child: Text(
                    slide.label.toUpperCase(),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: Colors.white,
                      fontFamily: 'monospace',
                      fontSize: 10.5,
                      fontWeight: FontWeight.w600,
                      letterSpacing: 1.0,
                    ),
                  ),
                ),
              ),
            ),
            if (_count > 1)
              Positioned(
                left: 0,
                right: 0,
                bottom: 10,
                child: Center(
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                    decoration: BoxDecoration(
                      color: const Color(0x8C050812),
                      borderRadius: BorderRadius.circular(999),
                      border: Border.all(color: Colors.white.withOpacity(0.14)),
                    ),
                    child: Row(mainAxisSize: MainAxisSize.min, children: [
                      for (var i = 0; i < _count; i++) ...[
                        if (i > 0) const SizedBox(width: 6),
                        Semantics(
                          button: true,
                          selected: i == active,
                          label: 'Show ${widget.slides[i].label} (${i + 1} of $_count)',
                          child: GestureDetector(
                            key: Key('store-hero-dot-$i'),
                            behavior: HitTestBehavior.opaque,
                            onTap: () => _goTo(i),
                            child: AnimatedContainer(
                              duration: const Duration(milliseconds: 300),
                              width: i == active ? 22 : 7,
                              height: 7,
                              decoration: BoxDecoration(
                                borderRadius: BorderRadius.circular(999),
                                color: i == active ? null : Colors.white.withOpacity(0.35),
                                gradient: i == active
                                    ? const LinearGradient(
                                        colors: [Color(0xFF2BD4FF), Color(0xFF8B5CF6)],
                                      )
                                    : null,
                                boxShadow: i == active
                                    ? [
                                        BoxShadow(
                                          color: const Color(0xFF54D7E9).withOpacity(0.7),
                                          blurRadius: 10,
                                        ),
                                      ]
                                    : null,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ]),
                  ),
                ),
              ),
          ]),
          ),
        ),
      ),
    );
  }
}
