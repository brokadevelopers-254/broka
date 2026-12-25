// Zeno's visual reference card inside the conversation, and a full-screen
// viewer for inspecting the reference screenshot closely.
//
// The provider's screenshot is never redrawn or watermarked: Broka's labels
// ("What to look for", "Next step", stage badge) sit outside the image frame.
// Images load from media.broka.co.ke via BrokaImage's network builder, with a
// distinct loading state, a friendly error fallback + Retry that never blocks
// the conversation, and tap-to-open pinch-to-zoom full-screen inspection.
import 'package:flutter/material.dart';

import '../../../main.dart' show BrokaColors;
import '../../../widgets/broka_image.dart';
import '../domain/zeno_visual_guide.dart';

class ZenoVisualCard extends StatelessWidget {
  const ZenoVisualCard({
    super.key,
    required this.guide,
    required this.onAction,
    this.interactive = true,
    this.imageLoader,
  });

  final ZenoVisualGuide guide;

  /// Sends a control tap's message through Zeno's normal conversational send path.
  final ValueChanged<String> onAction;

  /// False for older replies or while a reply is still arriving.
  final bool interactive;

  /// Tests inject a loader (defaults to BrokaImage.networkImageBuilder).
  final NetworkImageBuilder? imageLoader;

  @override
  Widget build(BuildContext context) {
    final asset = guide.asset;
    return Container(
      width: double.infinity,
      constraints: const BoxConstraints(maxWidth: 400),
      margin: const EdgeInsets.only(left: 0, bottom: 4),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(18),
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            Color.alphaBlend(BrokaColors.neonPurple.withOpacity(0.12), BrokaColors.bgCard),
            BrokaColors.bgCard,
          ],
        ),
        border: Border.all(color: BrokaColors.neonPurple.withOpacity(0.35)),
      ),
      child: Padding(
        padding: const EdgeInsets.all(10),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, mainAxisSize: MainAxisSize.min, children: [
          _StageStrip(guide: guide),
          if (asset != null) ...[
            const SizedBox(height: 8),
            _TapToZoomImage(asset: asset, imageLoader: imageLoader),
            const SizedBox(height: 6),
            Row(children: [
              const Icon(Icons.zoom_in_rounded, size: 14, color: BrokaColors.textMid),
              const SizedBox(width: 4),
              Expanded(
                child: Text(
                  asset.caption.isNotEmpty ? '${asset.caption}  ·  Tap to inspect' : 'Reference screenshot · Tap to inspect',
                  style: const TextStyle(color: BrokaColors.textMid, fontSize: 11, height: 1.3),
                ),
              ),
            ]),
            if (asset.lookFor.isNotEmpty) ...[
              const SizedBox(height: 10),
              const Text('What to look for',
                  style: TextStyle(color: BrokaColors.textHigh, fontSize: 13, fontWeight: FontWeight.w800)),
              const SizedBox(height: 4),
              for (final item in asset.lookFor)
                Padding(
                  padding: const EdgeInsets.only(bottom: 4),
                  child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    const Padding(
                      padding: EdgeInsets.only(top: 5, right: 6),
                      child: Icon(Icons.check_circle_rounded, size: 12, color: BrokaColors.neonCyan),
                    ),
                    Expanded(
                      child: Text(item, style: const TextStyle(color: BrokaColors.textMid, fontSize: 12.5, height: 1.38)),
                    ),
                  ]),
                ),
            ],
            if (asset.nextAction.isNotEmpty) ...[
              const SizedBox(height: 8),
              const Text('What the next action means',
                  style: TextStyle(color: BrokaColors.textHigh, fontSize: 13, fontWeight: FontWeight.w800)),
              const SizedBox(height: 4),
              Text(asset.nextAction,
                  style: const TextStyle(color: BrokaColors.textMid, fontSize: 12.5, height: 1.4)),
            ],
            if (asset.warnings.isNotEmpty) ...[
              const SizedBox(height: 8),
              Container(
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color: const Color(0xFFFFF3CD).withOpacity(0.07),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: const Color(0xFFFFC857).withOpacity(0.3)),
                ),
                // Render EVERY warning supplied by the trusted provider
                // manifest (web parity: all warnings, never just the first).
                // Column of wrapping Rows keeps small Android screens safe.
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (var i = 0; i < asset.warnings.length; i++)
                      Padding(
                        padding: EdgeInsets.only(bottom: i < asset.warnings.length - 1 ? 6 : 0),
                        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                          const Padding(
                            padding: EdgeInsets.only(top: 1),
                            child: Icon(Icons.info_outline_rounded, size: 14, color: Color(0xFFFFC857)),
                          ),
                          const SizedBox(width: 6),
                          Expanded(
                            child: Text(
                              asset.warnings[i],
                              key: i == 0
                                  ? const Key('visual-card-warning')
                                  : ValueKey('visual-card-warning-$i'),
                              style: const TextStyle(color: Color(0xFFF3D9A4), fontSize: 11.5, height: 1.38),
                            ),
                          ),
                        ]),
                      ),
                  ],
                ),
              ),
            ],
          ] else ...[
            const SizedBox(height: 6),
            Text(
              guide.transactionType != null
                  ? 'Talking about ${guide.stageLabel.toLowerCase()} (${guide.transactionType}) · reference image not repeated'
                  : 'Talking about ${guide.stageLabel.toLowerCase()} · reference image not repeated',
              style: const TextStyle(color: BrokaColors.textMid, fontSize: 12),
            ),
          ],
          if (guide.controls.isNotEmpty) ...[
            const SizedBox(height: 10),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final c in guide.controls)
                  _ControlChip(
                    key: ValueKey('vg-${c.id}'),
                    label: c.label,
                    primary: c.id == 'continue',
                    enabled: interactive,
                    onTap: () => onAction(c.message),
                  ),
              ],
            ),
          ],
        ]),
      ),
    );
  }
}

class _StageStrip extends StatelessWidget {
  const _StageStrip({required this.guide});
  final ZenoVisualGuide guide;

  @override
  Widget build(BuildContext context) {
    return Row(children: [
      const Icon(Icons.auto_awesome_rounded, size: 15, color: BrokaColors.neonPurple),
      const SizedBox(width: 6),
      Expanded(
        child: Text(
          '${guide.providerName} · ${guide.stageLabel}',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(color: BrokaColors.textHigh, fontSize: 12.5, fontWeight: FontWeight.w800),
        ),
      ),
      const SizedBox(width: 8),
      Text('Stage ${guide.stageIndex + 1} of ${guide.stageCount}',
          style: const TextStyle(color: BrokaColors.textMid, fontSize: 11, fontWeight: FontWeight.w600)),
    ]);
  }
}

class _ControlChip extends StatelessWidget {
  const _ControlChip({
    super.key,
    required this.label,
    required this.primary,
    required this.enabled,
    required this.onTap,
  });

  final String label;
  final bool primary;
  final bool enabled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final borderColor = primary ? BrokaColors.neonGreen : BrokaColors.neonPurple.withOpacity(0.45);
    return Material(
      color: primary ? BrokaColors.neonGreen.withOpacity(0.14) : BrokaColors.bgCard.withOpacity(0.85),
      shape: StadiumBorder(side: BorderSide(color: borderColor.withOpacity(enabled ? 1 : 0.4))),
      child: InkWell(
        customBorder: const StadiumBorder(),
        onTap: enabled ? onTap : null,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 34),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 8),
            child: Text(
              label,
              style: TextStyle(
                color: enabled ? (primary ? BrokaColors.neonGreen : BrokaColors.textHigh) : BrokaColors.textLow,
                fontSize: 12,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _TapToZoomImage extends StatelessWidget {
  const _TapToZoomImage({required this.asset, this.imageLoader});

  final ZenoVisualAsset asset;
  final NetworkImageBuilder? imageLoader;

  Future<void> _openFullScreen(BuildContext context) async {
    await Navigator.of(context).push(MaterialPageRoute<void>(
      settings: RouteSettings(name: '/zeno-visual-image/${asset.id}'),
      builder: (_) => ZenoVisualImageViewer(asset: asset, imageLoader: imageLoader),
    ));
  }

  @override
  Widget build(BuildContext context) {
    return Semantics(
      label: 'Open ${asset.title} full screen',
      button: true,
      child: Material(
        color: const Color(0xFF0B0E0C),
        borderRadius: BorderRadius.circular(12),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          key: const Key('visual-card-image-tap'),
          onTap: () => _openFullScreen(context),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 520),
            child: AspectRatio(
              aspectRatio: asset.aspectRatio,
              child: _GuideNetworkImage(asset: asset, imageLoader: imageLoader, forViewer: false),
            ),
          ),
        ),
      ),
    );
  }
}

/// Network image with separate loading and error states (BrokaImage's single
/// placeholder would otherwise show a spinner forever on failure).
class _GuideNetworkImage extends StatefulWidget {
  const _GuideNetworkImage({required this.asset, this.imageLoader, required this.forViewer});

  final ZenoVisualAsset asset;
  final NetworkImageBuilder? imageLoader;
  final bool forViewer;

  @override
  State<_GuideNetworkImage> createState() => _GuideNetworkImageState();
}

class _GuideNetworkImageState extends State<_GuideNetworkImage> {
  int _retry = 0;

  @override
  Widget build(BuildContext context) {
    final url = BrokaImage.networkUrl(widget.asset.url);
    if (url == null) return const _ImageFailed();
    final failed = ValueKey('vg-failed-${widget.asset.id}-$_retry');
    if (widget.imageLoader == null) {
      // Native Image.network with explicit loading and error states: loading
      // shows a spinner, a failed fetch shows an error card with Retry (never
      // an endless spinner), and Retry gets a fresh key so it re-fetches.
      return Image.network(
        url,
        key: ValueKey('vg-native-img-${widget.asset.id}-$_retry'),
        fit: BoxFit.contain,
        width: double.infinity,
        height: double.infinity,
        filterQuality: FilterQuality.medium,
        loadingBuilder: (context, child, progress) {
          if (progress == null) return child;
          return const ColoredBox(
            color: Color(0xFF0B0E0C),
            child: Center(
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                SizedBox(
                  width: 26,
                  height: 26,
                  child: CircularProgressIndicator(strokeWidth: 2.4, color: BrokaColors.neonCyan),
                ),
                SizedBox(height: 10),
                Text('Loading reference image…', style: TextStyle(color: BrokaColors.textMid, fontSize: 12)),
              ]),
            ),
          );
        },
        errorBuilder: (context, error, stack) => ColoredBox(
          key: failed,
          color: const Color(0xFF0B0E0C),
          child: _ImageFailed(onRetry: widget.forViewer ? null : () => setState(() => _retry++)),
        ),
      );
    }
    return KeyedSubtree(
      key: ValueKey('vg-img-${widget.asset.id}-$_retry'),
      child: widget.imageLoader!(
        url: url,
        fit: BoxFit.contain,
        width: double.infinity,
        placeholder: (context, _) => const ColoredBox(
          color: Color(0xFF0B0E0C),
          child: Center(
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              SizedBox(
                width: 26,
                height: 26,
                child: CircularProgressIndicator(strokeWidth: 2.4, color: BrokaColors.neonCyan),
              ),
              SizedBox(height: 10),
              Text('Loading reference image…', style: TextStyle(color: BrokaColors.textMid, fontSize: 12)),
            ]),
          ),
        ),
        errorWidget: (context, _, __) => ColoredBox(
          color: const Color(0xFF0B0E0C),
          child: _ImageFailed(
            onRetry: widget.forViewer ? null : () => setState(() => _retry++),
          ),
        ),
      ),
    );
  }
}

class _ImageFailed extends StatelessWidget {
  const _ImageFailed({this.onRetry});
  final VoidCallback? onRetry;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(18),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          const Icon(Icons.image_not_supported_outlined, color: BrokaColors.textMid, size: 30),
          const SizedBox(height: 8),
          const Text(
            "Reference image couldn't load. Zeno's explanation and your chat are unaffected.",
            textAlign: TextAlign.center,
            style: TextStyle(color: BrokaColors.textMid, fontSize: 12.5, height: 1.35),
          ),
          if (onRetry != null) ...[
            const SizedBox(height: 8),
            TextButton.icon(
              key: const Key('visual-card-image-retry'),
              onPressed: onRetry,
              icon: const Icon(Icons.refresh_rounded, size: 16, color: BrokaColors.neonCyan),
              label: const Text('Retry image', style: TextStyle(color: BrokaColors.neonCyan, fontSize: 12.5)),
            ),
          ],
        ]),
      ),
    );
  }
}

/// Full-screen inspection with pinch-to-zoom and pan, preserving aspect ratio.
class ZenoVisualImageViewer extends StatelessWidget {
  const ZenoVisualImageViewer({super.key, required this.asset, this.imageLoader});

  final ZenoVisualAsset asset;
  final NetworkImageBuilder? imageLoader;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      key: const Key('visual-image-viewer'),
      backgroundColor: const Color(0xFF080A09),
      appBar: AppBar(
        backgroundColor: const Color(0xFF101412),
        foregroundColor: Colors.white,
        elevation: 0,
        leading: IconButton(
          key: const Key('visual-viewer-close'),
          tooltip: 'Close image',
          onPressed: () => Navigator.of(context).maybePop(),
          icon: const Icon(Icons.arrow_back_ios_new_rounded),
        ),
        title: Text(asset.title, style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700)),
      ),
      body: SafeArea(
        child: Column(children: [
          Expanded(
            child: LayoutBuilder(builder: (context, box) {
              // Fit the 2:3 reference inside the viewport without distortion.
              final ratio = asset.aspectRatio;
              double w = box.maxWidth;
              double h = w / ratio;
              if (h > box.maxHeight) {
                h = box.maxHeight;
                w = h * ratio;
              }
              return Center(
                child: InteractiveViewer(
                  key: const Key('visual-viewer-zoom'),
                  minScale: 0.8,
                  maxScale: 5.0,
                  child: SizedBox(
                    width: w,
                    height: h,
                    child: _GuideNetworkImage(asset: asset, imageLoader: imageLoader, forViewer: true),
                  ),
                ),
              );
            }),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 6, 16, 12),
            child: Text(
              'Reference screenshot · Pinch to zoom · Interface on the provider\'s live site may differ',
              textAlign: TextAlign.center,
              style: TextStyle(color: Colors.grey.shade400, fontSize: 11.5),
            ),
          ),
        ]),
      ),
    );
  }
}
