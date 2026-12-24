// Loading existing deals/orders for context selection, and persisting only
// non-contact preparation metadata to Broka's lightweight draft endpoint.
//
// Rules encoded here:
//   * Existing deals come from GET /deal/ and relevant store orders from
//     GET /orders (and GET /stores/{id}/orders for a shop owner). Nothing
//     calls POST /deal/finalize or /deal/pay: preparing never creates a deal
//     or starts a payment.
//   * In a conversation, candidates must match the conversation's listing or
//     store AND the other participant - never a deal with the same person
//     on an unrelated item/shop just because the person matches.
//   * Counterparty contact fields typed for the provider stay on-device in
//     this session's memory cache. Only deal terms, ids and Broka's own
//     preparation status are sent to /escrow-preparations.
import 'dart:async';

import 'package:flutter/foundation.dart' show debugPrint;

import '../../../core/network/api_client.dart';
import '../../../services/api_service.dart';
import '../transaction_preparation.dart' show ProviderTarget;
import 'deal_context.dart';

class PreparationContextRepository {
  PreparationContextRepository({ApiClient? client}) : _client = client ?? apiClient;

  final ApiClient _client;

  /// Local, in-memory-only contact fields keyed by `<uid>:<sessionId>` so
  /// back/forward navigation within the app restores typed phone/email/name
  /// without sending another person's contact details to BROKA or writing
  /// them to disk. Bare preparation screens (no session) never touch this.
  static final Map<String, Map<String, String>> _contactDrafts = {};

  static String _ownerKey(String sessionId) => '${ApiService.currentUserId ?? ''}:$sessionId';

  static Map<String, String>? cachedContact(String sessionId) =>
      _contactDrafts[_ownerKey(sessionId)];

  static void cacheContact(
    String sessionId, {
    required String fullName,
    required String phone,
    required String email,
  }) {
    _contactDrafts[_ownerKey(sessionId)] = {
      'fullName': fullName,
      'phone': phone,
      'email': email,
    };
  }

  static void clearContactCache() => _contactDrafts.clear();

  /// Candidate existing deals/orders relevant to the selection context.
  ///
  /// [counterpartyId] null means the person-wide picker (provider list's
  /// "Use an existing deal"): all of the caller's deals/orders are listed.
  /// Non-null from a conversation restricts to that counterparty AND to the
  /// conversation's listing (when [listingId] given) or store (when
  /// [storeId] given, without a listing filter).
  Future<List<EscrowDealContext>> fetchCandidates({
    String? counterpartyId,
    String? listingId,
    String? storeId,
  }) async {
    final results = await Future.wait<dynamic>([
      _safeGet('/deal/'),
      _safeGet('/orders', query: {'scope': 'all', 'limit': '50'}),
      if (storeId != null && storeId.isNotEmpty)
        _safeGet('/stores/$storeId/orders', query: {'group': 'all', 'limit': '50'})
      else
        Future<dynamic>.value(null),
    ]);

    final myUid = ApiService.currentUserId;
    final cp = _cleanOrNull(counterpartyId);
    final lid = _cleanOrNull(listingId);
    final sid = _cleanOrNull(storeId);
    final candidates = <EscrowDealContext>[];
    final seen = <String>{};

    final dealsRaw = results[0];
    if (dealsRaw is List) {
      for (final raw in dealsRaw) {
        if (raw is! Map) continue;
        final j = raw.cast<String, dynamic>();
        final c = _dealCandidate(j, myUid, fallbackCounterpartyId: cp);
        if (c == null) continue;
        if (!_belongsToContext(c, cp: cp, lid: lid, sid: sid, myUid: myUid)) continue;
        if (seen.add(c.stableKey)) candidates.add(c);
      }
    }

    final ordersById = <String, Map<String, dynamic>>{};
    for (final listResp in [results[1], results[2]]) {
      if (listResp is Map && listResp['items'] is List) {
        for (final raw in listResp['items'] as List) {
          if (raw is! Map) continue;
          final j = raw.cast<String, dynamic>();
          final id = (j['id'] as String? ?? '').trim();
          if (id.isNotEmpty) ordersById[id] = j;
        }
      }
    }

    for (final j in ordersById.values) {
      final c = _orderCandidate(j, myUid, fallbackCounterpartyId: cp);
      if (c == null) continue;
      if (!_belongsToContext(c, cp: cp, lid: lid, sid: sid, myUid: myUid)) continue;
      if (seen.add(c.stableKey)) candidates.add(c);
    }

    candidates.sort((a, b) => (b.createdAtIso ?? '').compareTo(a.createdAtIso ?? ''));
    return candidates;
  }

  static String? _cleanOrNull(String? s) {
    final t = s?.trim() ?? '';
    return t.isEmpty ? null : t;
  }

  bool _belongsToContext(
    EscrowDealContext c, {
    required String? cp,
    required String? lid,
    required String? sid,
    required String? myUid,
  }) {
    // 1. The other participant must be the conversation's person when known.
    if (cp != null) {
      if (c.counterpartyId != cp) return false;
    }
    // 2. The deal/order must belong to this listing or shop - never another
    // transaction with the same person from somewhere else.
    if (lid != null) {
      final listingMatches = c.listingId == lid || c.listingIds.contains(lid);
      if (!listingMatches) return false;
    } else if (sid != null) {
      if (c.storeId != sid) return false;
    }
    // When a counterparty id wasn't supplied for a store thread but storeId
    // is known, only accept orders involving the current user (already
    // guaranteed by the endpoints) on this store.
    return true;
  }

  EscrowDealContext? _dealCandidate(
    Map<String, dynamic> j,
    String? myUid, {
    required String? fallbackCounterpartyId,
  }) {
    final dealId = (j['id'] as String? ?? '').trim();
    if (dealId.isEmpty) return null;
    final buyerId = (j['buyer_id'] as String? ?? '').trim();
    final sellerId = (j['seller_id'] as String? ?? '').trim();
    final buyerName = (j['buyer_name'] as String? ?? '').trim();
    final sellerName = (j['seller_name'] as String? ?? '').trim();

    String? cpId;
    String cpName = '';
    String? role;
    var roleFromRecord = false;
    if (myUid != null && buyerId == myUid && sellerId.isNotEmpty) {
      cpId = sellerId;
      cpName = sellerName;
      role = 'buyer';
      roleFromRecord = true;
    } else if (myUid != null && sellerId == myUid && buyerId.isNotEmpty) {
      cpId = buyerId;
      cpName = buyerName;
      role = 'seller';
      roleFromRecord = true;
    } else if (fallbackCounterpartyId != null) {
      // Server rows normally belong to the caller; this only applies to a
      // fixture without our uid, and never overrides a known counterparty.
      cpId = sellerId.isNotEmpty && sellerId != myUid ? sellerId : buyerId;
      cpName = cpId == sellerId ? sellerName : buyerName;
    }
    if (fallbackCounterpartyId != null && cpId != fallbackCounterpartyId) return null;

    final listingId = _cleanOrNull(j['listing_id'] as String?);
    final storeId = _cleanOrNull(j['store_id'] as String?);
    final listingName = (j['listing_name'] as String? ?? '').trim();
    final currency = _cleanOrNull(j['currency'] as String?) ?? 'KES';
    final status = (j['status'] as String? ?? '').trim();

    return EscrowDealContext(
      dealId: dealId,
      listingId: listingId,
      storeId: storeId,
      conversationListingId: listingId,
      conversationStoreId: storeId,
      counterpartyId: cpId,
      counterpartyName: cpName,
      itemDescription: listingName,
      agreedAmount: (j['agreed_price'] as num?)?.toDouble(),
      currency: currency,
      role: role,
      roleKnownFromRecord: roleFromRecord,
      isExisting: true,
      statusLabel: status.isEmpty ? 'Recorded deal' : 'Deal · $status',
      createdAtIso: j['created_at'] as String?,
    );
  }

  EscrowDealContext? _orderCandidate(
    Map<String, dynamic> j,
    String? myUid, {
    required String? fallbackCounterpartyId,
  }) {
    final id = (j['id'] as String? ?? '').trim();
    if (id.isEmpty) return null;
    final store = j['store'] is Map ? (j['store'] as Map).cast<String, dynamic>() : const <String, dynamic>{};
    final orderStoreId = _cleanOrNull(j['store_id'] as String?) ?? _cleanOrNull(store['id'] as String?);
    final storeName = (store['name'] as String? ?? '').trim();
    final buyerId = _cleanOrNull(j['buyer_id'] as String?);
    final buyerName = (j['buyer_name'] as String? ?? '').trim();
    final ref = (j['reference'] as String? ?? '').trim();

    final names = [
      for (final n in (j['item_names'] as List? ?? const []))
        if (n != null && '$n'.trim().isNotEmpty) '$n'.trim(),
    ];
    var item = names.join(', ');
    final count = (j['item_count'] as num?)?.toInt() ?? names.length;
    if (count > names.length && item.isNotEmpty) item += ' +${count - names.length} more';

    // An order from the shop side is the buyer's purchase; from the buyer
    // side its counterparty is the shop owner (resolved by the conversation).
    final iAmBuyer = myUid != null && buyerId == myUid;
    String? cpId;
    String cpName = '';
    String? role;
    var roleFromRecord = false;
    if (buyerId != null && myUid != null && buyerId != myUid) {
      cpId = buyerId;
      cpName = buyerName;
      role = 'seller';
      roleFromRecord = true;
    } else if (iAmBuyer) {
      cpId = fallbackCounterpartyId;
      cpName = storeName;
      role = 'buyer';
      roleFromRecord = true;
    }
    if (fallbackCounterpartyId != null && cpId != null && cpId != fallbackCounterpartyId) {
      return null;
    }
    if (fallbackCounterpartyId != null && cpId == null && !iAmBuyer) return null;
    // Buyer viewing an order: its counterparty is the shop's owner. If the
    // conversation supplied that owner's id, use it; without a matching
    // store or conversation owner id we never guess across shops.
    if (iAmBuyer && fallbackCounterpartyId == null) {
      cpId = null;
      cpName = storeName;
    }

    final totalMinor = j['total_minor'] as num?;
    final statusLabel = (j['status_label'] as String? ?? j['status'] as String? ?? '').trim();
    final listingIds = [
      for (final l in (j['listing_ids'] as List? ?? const [])) if (l is String && l.isNotEmpty) l,
    ];
    final firstListing = listingIds.isNotEmpty ? listingIds.first : null;

    return EscrowDealContext(
      orderId: id,
      orderReference: ref,
      listingId: firstListing,
      listingIds: listingIds,
      storeId: orderStoreId,
      conversationStoreId: orderStoreId,
      counterpartyId: cpId,
      counterpartyName: cpName,
      itemDescription: item,
      agreedAmount: totalMinor != null ? totalMinor.toDouble() / 100.0 : null,
      currency: _cleanOrNull(j['currency'] as String?) ?? 'KES',
      role: role,
      roleKnownFromRecord: roleFromRecord,
      isExisting: true,
      statusLabel: ref.isNotEmpty
          ? 'Order $ref${statusLabel.isNotEmpty ? ' · $statusLabel' : ''}'
          : (statusLabel.isNotEmpty ? 'Order · $statusLabel' : 'Store order'),
      createdAtIso: (j['updated_at'] ?? j['created_at']) as String?,
    );
  }

  /// Fills in detail-view fields once ONE candidate is chosen (order line
  /// items, confirmed/display total and buyer's contact phone; listing name
  /// for a deal row that predates enriched fields). Never invents a value:
  /// a failed fetch leaves fields as they were (still needed).
  Future<EscrowDealContext> enrichSelected(EscrowDealContext c) async {
    var out = c;
    if (c.orderId != null) {
      final raw = await _safeGet('/orders/${c.orderId}');
      if (raw is Map) {
        final j = raw.cast<String, dynamic>();
        final items = <String>[];
        for (final it in (j['items'] as List? ?? const [])) {
          if (it is Map && (it['name'] as String? ?? '').trim().isNotEmpty) {
            final qty = (it['quantity'] ?? it['final_quantity'] ?? it['requested_quantity']) as num?;
            final name = (it['name'] as String).trim();
            items.add(qty != null && qty > 1 ? '$name × ${qty.toInt()}' : name);
          }
        }
        final totals = j['totals'] is Map ? (j['totals'] as Map) : const {};
        final minor = totals['display_total_minor'] as num? ?? totals['total_minor'] as num?;
        final fulfilment = j['fulfilment'] is Map
            ? (j['fulfilment'] as Map).cast<String, dynamic>()
            : const <String, dynamic>{};
        final contactPhone = (fulfilment['contact_phone'] as String? ?? '').trim();
        final buyer = j['buyer'] is Map ? (j['buyer'] as Map).cast<String, dynamic>() : const {};
        final buyerId = (buyer['id'] as String? ?? '').trim();
        final buyerName = (j['buyer_name'] as String? ?? (buyer['name'] as String? ?? '')).trim();
        final currency = _cleanOrNull(j['currency'] as String?) ?? out.currency;

        final myUid = ApiService.currentUserId;
        final role = out.role ?? (myUid != null && buyerId.isNotEmpty
            ? (myUid == buyerId ? 'buyer' : 'seller')
            : null);
        // The order's contact phone belongs to the buyer: only prefill it as
        // the OTHER party's number when the buyer IS the counterparty.
        final counterpartyIsBuyer = role == 'seller' ||
            (out.counterpartyId != null && out.counterpartyId == buyerId);
        final phoneToUse = counterpartyIsBuyer && contactPhone.isNotEmpty
            ? contactPhone
            : out.counterpartyPhone;

        final store = j['store'] is Map ? (j['store'] as Map) : const {};
        out = out.copyWith(
          counterpartyId: out.counterpartyId ?? (counterpartyIsBuyer && buyerId.isNotEmpty ? buyerId : null),
          counterpartyName: out.counterpartyName.isNotEmpty
              ? out.counterpartyName
              : (counterpartyIsBuyer
                  ? buyerName
                  : ((store['name'] as String? ?? '').trim().isNotEmpty
                      ? store['name'] as String
                      : out.counterpartyName)),
          counterpartyPhone: phoneToUse,
          itemDescription: items.isNotEmpty ? items.join(', ') : out.itemDescription,
          agreedAmount: minor != null ? minor.toDouble() / 100.0 : out.agreedAmount,
          currency: currency,
          role: role,
          roleKnownFromRecord: out.roleKnownFromRecord || role != null,
        );
      }
    } else if (c.dealId != null && !c.hasItem && c.listingId != null) {
      final raw = await _safeGet('/listings/${c.listingId}');
      if (raw is Map) {
        final name = (raw['name'] as String? ?? '').trim();
        if (name.isNotEmpty) out = out.copyWith(itemDescription: name);
      }
    }
    return out;
  }

  /// A counterparty's phone number only when already accessible to the
  /// caller through an existing public profile endpoint. Returns null on
  /// any non-map body, missing field or error - never a made-up number.
  Future<String?> accessibleCounterpartyPhone(String? counterpartyId) async {
    final id = _cleanOrNull(counterpartyId);
    if (id == null) return null;
    final raw = await _safeGet('/traders/$id');
    if (raw is Map) {
      final p = raw['phone'];
      if (p is String && p.trim().isNotEmpty) return p.trim();
    }
    return null;
  }

  /// Saves the context's non-contact metadata under [sessionId] on Broka's
  /// server. Upsert semantics on the server mean repeating this on every
  /// back/forward step updates one row. Never throws: offline the local
  /// journey and contact cache still work.
  Future<void> syncMetadata({
    required String sessionId,
    required EscrowDealContext context,
    required ProviderTarget target,
    required PreparationLifecycle lifecycle,
  }) async {
    final domain = target.domain.trim().isNotEmpty
        ? target.domain.trim()
        : (Uri.tryParse(target.websiteUrl)?.host ?? '').replaceFirst('www.', '');
    if (target.id.trim().isEmpty && target.name.trim().isEmpty) return;
    final payload = <String, dynamic>{
      'id': sessionId,
      'provider_id': target.id.trim().isNotEmpty ? target.id.trim() : target.name.trim(),
      'provider_domain': domain,
      'counterparty_id': context.counterpartyId,
      'deal_id': context.dealId,
      'listing_id': context.listingId,
      'order_id': context.orderId,
      'store_id': context.storeId,
      'conversation_listing_id': context.conversationListingId,
      'conversation_store_id': context.conversationStoreId,
      'item_description': context.itemDescription.trim().isEmpty ? null : context.itemDescription.trim(),
      'amount': context.agreedAmount,
      'currency': context.currency.trim().isEmpty ? 'KES' : context.currency.trim().toUpperCase(),
      'role': context.role == 'buyer' || context.role == 'seller' ? context.role : null,
      'status': lifecycle.wireName,
    };
    try {
      await _client.post('/escrow-preparations', payload);
    } catch (e) {
      debugPrint('[preparation] metadata sync skipped: ${e.runtimeType}');
    }
  }

  Future<dynamic> _safeGet(String path, {Map<String, String>? query}) async {
    try {
      return await _client.get(path, queryParams: query);
    } catch (_) {
      return null;
    }
  }
}

final preparationContextRepository = PreparationContextRepository();
