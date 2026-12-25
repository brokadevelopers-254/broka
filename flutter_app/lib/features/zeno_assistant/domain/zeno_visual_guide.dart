// Structured payload for Zeno's visual escrow guidance (Stage 2).
//
// Everything visual - URLs, look-for checkpoints, stage ids and interactive
// controls - comes from the backend provider manifest (zeno_assistant/
// visual_guides), never from the model's free text. Image URLs are accepted
// only from https://media.broka.co.ke, so a malformed or foreign URL can never
// be rendered in Zeno's chat.
import '../../safe_payment/preparation/deal_context.dart';

class ZenoVisualControl {
  const ZenoVisualControl({required this.id, required this.label, required this.message});

  final String id;
  final String label;
  final String message;

  static ZenoVisualControl? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final id = raw['id'], label = raw['label'], message = raw['message'];
    if (id is! String || label is! String || message is! String) return null;
    if (label.trim().isEmpty || message.trim().isEmpty || label.length > 40) return null;
    return ZenoVisualControl(id: id.trim(), label: label.trim(), message: message.trim());
  }

  Map<String, dynamic> toJson() => {'id': id, 'label': label, 'message': message};
}

class ZenoVisualAsset {
  const ZenoVisualAsset({
    required this.id,
    required this.url,
    required this.title,
    required this.caption,
    required this.purpose,
    required this.stage,
    required this.transactionType,
    required this.width,
    required this.height,
    required this.lookFor,
    required this.nextAction,
    this.warnings = const [],
  });

  final String id;
  final String url;
  final String title;
  final String caption;
  final String purpose;
  final String stage;
  final String transactionType;
  final int width;
  final int height;
  final List<String> lookFor;
  final String nextAction;
  final List<String> warnings;

  /// All guide images live in the R2 public asset domain, never elsewhere.
  static bool isTrustedMediaUrl(String url) {
    final u = Uri.tryParse(url.trim());
    return u != null && u.scheme == 'https' && u.host.toLowerCase() == 'media.broka.co.ke' && !u.hasQuery && u.path.startsWith('/img/');
  }

  double get aspectRatio {
    if (width <= 0 || height <= 0) return 1000 / 1500;
    return width / height;
  }

  static ZenoVisualAsset? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final id = raw['id'], url = raw['url'];
    if (id is! String || url is! String || !isTrustedMediaUrl(url)) return null;
    final w = raw['width'], h = raw['height'];
    return ZenoVisualAsset(
      id: id,
      url: url.trim(),
      title: (raw['title'] as String?) ?? 'Reference screen',
      caption: (raw['caption'] as String?) ?? '',
      purpose: (raw['purpose'] as String?) ?? '',
      stage: (raw['stage'] as String?) ?? '',
      transactionType: (raw['transaction_type'] as String?) ?? 'all',
      width: w is int ? w : (int.tryParse('$w') ?? 1000),
      height: h is int ? h : (int.tryParse('$h') ?? 1500),
      lookFor: [
        for (final s in (raw['look_for'] as List? ?? const []))
          if (s is String && s.trim().isNotEmpty) s.trim(),
      ],
      nextAction: (raw['next_action'] as String?) ?? '',
      warnings: [
        for (final s in (raw['warnings'] as List? ?? const []))
          if (s is String && s.trim().isNotEmpty) s.trim(),
      ],
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'url': url,
        'title': title,
        'caption': caption,
        'purpose': purpose,
        'stage': stage,
        'transaction_type': transactionType,
        'width': width,
        'height': height,
        'look_for': lookFor,
        'next_action': nextAction,
        'warnings': warnings,
      };
}

class ZenoVisualGuide {
  const ZenoVisualGuide({
    required this.providerId,
    required this.providerName,
    required this.stage,
    required this.stageIndex,
    required this.stageCount,
    required this.stageLabel,
    required this.controls,
    this.website = '',
    this.transactionType,
    this.asset,
  });

  final String providerId;
  final String providerName;
  final String website;
  final String stage;
  final int stageIndex;
  final int stageCount;
  final String stageLabel;
  final String? transactionType;
  final List<ZenoVisualControl> controls;
  final ZenoVisualAsset? asset;

  static ZenoVisualGuide? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final pid = raw['provider_id'], stage = raw['stage'];
    if (pid is! String || stage is! String || pid.isEmpty) return null;
    final controls = <ZenoVisualControl>[];
    for (final c in (raw['controls'] as List? ?? const [])) {
      final parsed = ZenoVisualControl.fromJson(c);
      if (parsed != null) controls.add(parsed);
    }
    return ZenoVisualGuide(
      providerId: pid,
      providerName: (raw['provider_name'] as String?) ?? 'Provider',
      website: (raw['website'] as String?) ?? '',
      stage: stage,
      stageIndex: raw['stage_index'] is int ? raw['stage_index'] as int : 0,
      stageCount: raw['stage_count'] is int ? raw['stage_count'] as int : 3,
      stageLabel: (raw['stage_label'] as String?) ?? stage,
      transactionType: raw['transaction_type'] as String?,
      controls: controls,
      asset: ZenoVisualAsset.fromJson(raw['asset']),
    );
  }

  Map<String, dynamic> toJson() => {
        'provider_id': providerId,
        'provider_name': providerName,
        'website': website,
        'stage': stage,
        'stage_index': stageIndex,
        'stage_count': stageCount,
        'stage_label': stageLabel,
        if (transactionType != null) 'transaction_type': transactionType,
        'controls': [for (final c in controls) c.toJson()],
        if (asset != null) 'asset': asset!.toJson(),
      };
}

/// Launch configuration for opening Zeno's visual guide from a provider card
/// or from a Stage 1 deal context. Carries only what is already known: a null
/// dealContext or unknown role/amount stays unknown on the server.
class ZenoEscrowGuideConfig {
  const ZenoEscrowGuideConfig({
    required this.providerId,
    this.dealContext,
    this.initialStage,
    this.initialTransactionType,
    this.opener = 'Guide me through Kenya Escrow',
  });

  final String providerId;
  final EscrowDealContext? dealContext;
  final String? initialStage;
  final String? initialTransactionType;
  final String opener;

  /// Normalises directory ids ("kenyaescrow") to the manifest id ("kenya_escrow").
  static String canonicalProviderId(String raw) {
    final k = raw.trim().toLowerCase().replaceAll('-', '_');
    if (k == 'kenyaescrow' || k == 'kenya_escrow') return 'kenya_escrow';
    return k;
  }
}
