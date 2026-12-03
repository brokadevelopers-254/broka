// What waits on a store when its owner opens or resumes BROKA, and what
// the app has already told them.
//
// WHAT COUNTS
// ===========
// Everything here is the server's: the orders waiting on the store are its
// "To do" group (GET /stores/{id}/orders?group=needs_action, counted by
// /orders/summary) and the updates are the unread ones in the owner's feed
// (GET /orders/notifications?unread_only=true, the store's own - a store
// owner who also buys has buyer updates there too). The app adds nothing up
// that the server did not count.
//
// WHEN IT IS WORTH A POPUP
// ========================
// Only when something has arrived that the owner has not been shown: an
// unread update whose id is not in the ledger below. Read updates never
// count - opening an order, here or on the website, reads them - and an
// update that was shown once is not shown again, however often the app is
// reopened, until a NEW one arrives; then the popup is the whole picture
// (every order waiting, every unread update), once, not one per order.
//
// WHAT OPENING IS NOT
// ===================
// Looking is not answering. Nothing here marks anything read or answers an
// order; the store's five-minute text for a new order goes on until the
// store accepts, changes or declines it (backend store_orders/messages.py:
// the store's "new order" text is not cancelled by the order being opened).
import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import 'models/store_order.dart';

class OrderAttention {
  const OrderAttention({
    required this.storeId,
    this.waiting = 0,
    this.newRequests = 0,
    this.toPrepare = 0,
    this.orders = const [],
    this.updates = const [],
  });

  final String storeId;

  /// Orders waiting on the store now: the server's "To do" count.
  final int waiting;

  /// Of those, the new requests nobody has answered, and the confirmed
  /// orders still to prepare (the server's `new` and `to_fulfil` counts).
  final int newRequests;
  final int toPrepare;

  /// The first few of them, the one with the soonest deadline first - what
  /// the popup lists, and what View order opens.
  final List<StoreOrderSummary> orders;

  /// The store's unread updates, newest first.
  final List<StoreOrderUpdate> updates;

  bool get isEmpty => waiting == 0 && updates.isEmpty;

  /// What would earn a popup: each unread update, by id. An order waiting
  /// with nothing unread about it was opened already.
  Set<String> get keys => {for (final u in updates) 'update:${u.id}'};

  /// The order View order opens: the one that is most urgent - a request
  /// with the soonest deadline - else the order the newest unread update is
  /// about. Null when there is none.
  String? get leadOrderId => orders.firstOrNull?.id ?? updates.firstOrNull?.orderId;

  String? get leadReference {
    final first = orders.firstOrNull;
    if (first != null) return first.reference;
    return null;
  }

  /// "3 orders need you", or - with only updates - "2 updates on your orders".
  String get title {
    if (waiting > 0) return waiting == 1 ? '1 order needs you' : '$waiting orders need you';
    final n = updates.length;
    return n == 1 ? '1 update on your orders' : '$n updates on your orders';
  }

  /// The breakdown under the title, in the server's own counts.
  List<String> get lines => [
        if (newRequests > 0)
          newRequests == 1 ? '1 new request to answer' : '$newRequests new requests to answer',
        if (toPrepare > 0)
          toPrepare == 1 ? '1 confirmed order to prepare' : '$toPrepare confirmed orders to prepare',
        if (updates.isNotEmpty)
          updates.length == 1 ? '1 unread update' : '${updates.length} unread updates',
      ];
}

/// The updates the owner was shown in a popup, per account, so one is never
/// shown twice: after the owner opens an order, navigates, or the app is
/// closed and opened again. Kept on this phone; capped, oldest dropped.
class OrderAttentionLedger {
  OrderAttentionLedger._();

  static const _keyPrefix = 'order_attention_shown_v1:';
  static const _kept = 200;

  static String _key(String userId) => '$_keyPrefix$userId';

  static Future<Set<String>> shown(String userId, {SharedPreferences? prefs}) async {
    final p = prefs ?? await SharedPreferences.getInstance();
    final raw = p.getString(_key(userId));
    if (raw == null) return <String>{};
    try {
      final decoded = jsonDecode(raw);
      return decoded is List ? {for (final k in decoded) if (k is String) k} : <String>{};
    } catch (_) {
      return <String>{};
    }
  }

  static Future<void> record(String userId, Iterable<String> keys, {SharedPreferences? prefs}) async {
    final p = prefs ?? await SharedPreferences.getInstance();
    final all = (await shown(userId, prefs: p)).toList()..addAll(keys);
    final unique = <String>{...all}.toList();
    final kept = unique.length > _kept ? unique.sublist(unique.length - _kept) : unique;
    await p.setString(_key(userId), jsonEncode(kept));
  }
}
