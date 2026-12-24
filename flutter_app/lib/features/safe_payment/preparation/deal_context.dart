// Data models for deal-context selection in external escrow preparation.
//
// A DealContext is what the person intends to handle with an external
// provider - never a new kind of Deal, order or payment record. An empty item
// or a null amount/role means "not known yet", never a guess: a conversation
// is not a deal, and a listing's asking price is not an agreed amount.
import 'dart:math';

/// Broka's preparation-only lifecycle. Never evidence that an external
/// provider accepted a transaction or received money.
enum PreparationLifecycle {
  draft('DRAFT', 'Draft'),
  detailsConfirmed('DETAILS_CONFIRMED', 'Details confirmed'),
  readyForProvider('READY_FOR_PROVIDER', 'Ready for provider');

  const PreparationLifecycle(this.wireName, this.label);
  final String wireName;
  final String label;

  static PreparationLifecycle fromWire(Object? value) {
    for (final s in PreparationLifecycle.values) {
      if (s.wireName == value) return s;
    }
    return PreparationLifecycle.draft;
  }
}

/// What is already known about a conversation when the person taps Escrow.
/// `threadRole` is which side of the chat they are on - context only, never
/// used to assume their role in a transaction that isn't recorded yet.
class EscrowConversationContext {
  const EscrowConversationContext({
    this.counterpartyId,
    required this.counterpartyName,
    this.listingId,
    this.listingName = '',
    this.storeId,
    this.storeName = '',
    this.threadRole,
  });

  final String? counterpartyId;
  final String counterpartyName;
  final String? listingId;
  final String listingName;
  final String? storeId;
  final String storeName;
  final String? threadRole;
}

const Object _keep = Object();

/// One candidate or in-progress deal context. Fields stay null/empty when
/// the underlying deal, order or user input hasn't supplied them.
class EscrowDealContext {
  const EscrowDealContext({
    this.dealId,
    this.orderId,
    this.orderReference = '',
    this.listingId,
    this.listingIds = const [],
    this.storeId,
    this.conversationListingId,
    this.conversationStoreId,
    this.counterpartyId,
    this.counterpartyName = '',
    this.counterpartyPhone,
    this.itemDescription = '',
    this.agreedAmount,
    this.currency = 'KES',
    this.role,
    this.roleKnownFromRecord = false,
    this.isExisting = false,
    this.statusLabel = '',
    this.createdAtIso,
  });

  final String? dealId;
  final String? orderId;
  final String orderReference;
  final String? listingId;
  final List<String> listingIds;
  final String? storeId;
  final String? conversationListingId;
  final String? conversationStoreId;

  final String? counterpartyId;
  final String counterpartyName;

  /// Only ever filled from data already accessible to this user (an order's
  /// own contact phone for the buyer, or a public profile phone). Null when
  /// unknown - never fetched by guessing or fabricated.
  final String? counterpartyPhone;

  final String itemDescription;
  final double? agreedAmount;
  final String currency;

  /// 'buyer' or 'seller', or null while unconfirmed.
  final String? role;

  /// True when [role] came from an existing Deal/StoreOrder row whose buyer or
  /// seller id is this user's id (not merely the chat's thread role).
  final bool roleKnownFromRecord;

  final bool isExisting;
  final String statusLabel;
  final String? createdAtIso;

  bool get hasItem => itemDescription.trim().isNotEmpty;
  bool get hasAmount => agreedAmount != null && agreedAmount! > 0;
  bool get hasRole => role == 'buyer' || role == 'seller';
  bool get isComplete => hasItem && hasAmount && hasRole;

  String get stableKey {
    if (dealId != null && dealId!.isNotEmpty) return 'deal-$dealId';
    if (orderId != null && orderId!.isNotEmpty) return 'order-$orderId';
    return 'draft-${counterpartyId ?? counterpartyName}-$listingId-$itemDescription';
  }

  EscrowDealContext copyWith({
    String? dealId,
    String? orderId,
    String? orderReference,
    String? listingId,
    List<String>? listingIds,
    String? storeId,
    String? conversationListingId,
    String? conversationStoreId,
    Object? counterpartyId = _keep,
    String? counterpartyName,
    Object? counterpartyPhone = _keep,
    String? itemDescription,
    Object? agreedAmount = _keep,
    String? currency,
    Object? role = _keep,
    bool? roleKnownFromRecord,
    bool? isExisting,
    String? statusLabel,
    String? createdAtIso,
  }) =>
      EscrowDealContext(
        dealId: dealId ?? this.dealId,
        orderId: orderId ?? this.orderId,
        orderReference: orderReference ?? this.orderReference,
        listingId: listingId ?? this.listingId,
        listingIds: listingIds ?? this.listingIds,
        storeId: storeId ?? this.storeId,
        conversationListingId: conversationListingId ?? this.conversationListingId,
        conversationStoreId: conversationStoreId ?? this.conversationStoreId,
        counterpartyId: counterpartyId == _keep ? this.counterpartyId : counterpartyId as String?,
        counterpartyName: counterpartyName ?? this.counterpartyName,
        counterpartyPhone:
            counterpartyPhone == _keep ? this.counterpartyPhone : counterpartyPhone as String?,
        itemDescription: itemDescription ?? this.itemDescription,
        agreedAmount: agreedAmount == _keep ? this.agreedAmount : agreedAmount as double?,
        currency: currency ?? this.currency,
        role: role == _keep ? this.role : role as String?,
        roleKnownFromRecord: roleKnownFromRecord ?? this.roleKnownFromRecord,
        isExisting: isExisting ?? this.isExisting,
        statusLabel: statusLabel ?? this.statusLabel,
        createdAtIso: createdAtIso ?? this.createdAtIso,
      );
}

/// Formats a confirmed or draft amount with thousands separators and no
/// trailing ".00" for whole amounts (for display beside the currency code).
String formatDealAmount(double value) {
  final whole = value.truncateToDouble() == value;
  final digits = value.toStringAsFixed(whole ? 0 : 2);
  final parts = digits.split('.');
  final chars = parts[0].split('');
  final out = <String>[];
  for (var i = 0; i < chars.length; i++) {
    if (i > 0 && (chars.length - i) % 3 == 0) out.add(',');
    out.add(chars[i]);
  }
  final head = out.join();
  return parts.length == 2 ? '$head.${parts[1]}' : head;
}

/// Fresh opaque session id for one preparation journey. Reused across
/// back/forward steps of that journey so persistence updates one row.
String newPreparationSessionId() {
  final r = Random.secure();
  return 'prep_${List.generate(16, (_) => r.nextInt(256).toRadixString(16).padLeft(2, '0')).join()}';
}
