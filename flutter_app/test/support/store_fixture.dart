// A stand-in backend for My Store's command centre: a store with a week of
// numbers, products in every state, orders at each stage, reviews, and no
// campaigns yet. The screenshot harness (test/screenshots/) draws it; the
// command centre's tests drive it and read back what the screens asked.
import 'dart:convert';

import 'package:http/http.dart' as http;

http.Response fixtureJson(Object? body, [int status = 200]) =>
    http.Response(jsonEncode(body), status, headers: {'content-type': 'application/json'});

String _day(int back) =>
    DateTime.now().subtract(Duration(days: back)).toIso8601String().substring(0, 10);
String _at(Duration ago) => DateTime.now().toUtc().subtract(ago).toIso8601String();

Map<String, dynamic> _kpi(int v, int prev) => {
      'value': v,
      'previous': prev,
      'change_percent': prev == 0 ? null : (v - prev) * 100 / prev,
      'exact': true,
    };

class StoreFixture {
  StoreFixture({this.artBase});

  /// Where product and shop pictures are served from ("https://img.test/"
  /// in the harness). Null: nothing has a picture.
  final String? artBase;

  /// Every request, in order.
  final List<http.Request> requests = [];

  /// Answers that replace the usual one, by "METHOD /path".
  final Map<String, http.Response Function(http.Request)> overrides = {};

  http.Response handle(http.Request r) {
    requests.add(r);
    final override = overrides['${r.method} ${r.url.path}'];
    return override != null ? override(r) : _route(r);
  }

  Map<String, dynamic> _store() => {
        'id': 's1',
        'name': 'Clanix Electronics',
        'slug': 'clanix',
        'url': 'https://broka.co.ke/store/clanix',
        'category': 'Electronics',
        'categories': ['Electronics', 'Gaming'],
        'description': 'Genuine phones, laptops and accessories, with same-day delivery in Nairobi.',
        'county': 'Nairobi',
        'subcounty': 'Starehe',
        'location_description': 'Moi Avenue, Bazaar Plaza',
        'business_email': 'sales@clanix.co.ke',
        'business_email_verified': true,
        'logo': null,
        'cover': null,
        'photo_images': [
          if (artBase != null) ...[
            {'id': 'p1', 'thumb': '${artBase}electronics/tvs', 'medium': '${artBase}electronics/tvs',
                'large': '${artBase}electronics/tvs'},
            {'id': 'p2', 'thumb': '${artBase}electronics/audio', 'medium': '${artBase}electronics/audio',
                'large': '${artBase}electronics/audio'},
          ],
        ],
        'logo_url': artBase == null ? null : '${artBase}electronics/wearables',
        'photos': [],
        'owner': {'verified': true, 'rating': 4.8, 'completed_deals': 12,
            'member_since': '2025-01-10T00:00:00'},
        'is_active': true,
        'listing_count': 6,
        'store_type': 'physical',
        'opening_hours_available': false,
        'service_areas': ['Nairobi'],
        'orders_enabled': true,
        'accepting_orders': true,
      };

  Map<String, dynamic> _insights(int days) {
    final visits = [3, 5, 4, 8, 6, 11, 9, 7, 12, 10, 14, 9, 13, 16];
    List<Map<String, dynamic>> series(List<int> v) => [
          for (var i = 0; i < days; i++) {'date': _day(days - 1 - i), 'count': v[i % v.length]},
        ];
    return {
      'store': {
        'id': 's1', 'name': 'Clanix Electronics', 'slug': 'clanix', 'is_active': true,
        'rating': 8.4, 'review_count': 6, 'response_minutes': 22.0, 'rank': 3, 'stores_total': 37,
        'products': 6, 'live_visitors': 2,
        'rating_breakdown': {'review': 0.88, 'response': 0.76, 'tenure': 0.5, 'confidence': 0.6},
        'rating_explanation': 'Reviews score 88/100 across 6 reviews; you reply in about 22 min; '
            'time on BROKA contributes 50/100.',
      },
      'period': {'days': days, 'from': _day(days - 1), 'to': _day(0)},
      'kpis': {
        'visits': _kpi(days == 7 ? 46 : 212, days == 7 ? 31 : 180),
        'product_views': _kpi(days == 7 ? 138 : 610, days == 7 ? 97 : 540),
        'saves': _kpi(9, 4),
        'likes': _kpi(5, 5),
        'interested_buyers': _kpi(6, 3),
        'chats': _kpi(5, 7),
        'messages': _kpi(31, 22),
        'shares': _kpi(12, 0),
      },
      'series': {
        'visits': series(visits),
        'product_views': series([9, 14, 12, 22, 18, 31, 27, 20, 33, 29, 35, 24, 30, 38]),
        'chats': series([0, 1, 0, 2, 1, 1, 0, 1, 2, 0, 1, 1, 0, 2]),
        'rating': [for (var i = 0; i < days; i++) {'date': _day(days - 1 - i), 'value': 7.6 + i * 0.8 / days}],
        'reviews': series([0, 0, 1, 0, 0, 1, 0, 0, 0, 1, 0, 0, 1, 0]),
        'response_minutes': [
          for (var i = 0; i < days; i++) {'date': _day(days - 1 - i), 'value': 48.0 - i * 26 / days},
        ],
      },
      'sources': {
        'visits_by_source': {'whatsapp': 21, 'tiktok': 11, 'instagram': 7, 'qr': 4, 'direct': 3},
        'visits_by_surface': {'app': 12, 'web': 34},
        'shares_by_channel': {'whatsapp': 9, 'tiktok': 3},
      },
      'top_products': [
        {'id': 'l1', 'name': 'Samsung Galaxy A15 128GB', 'price': 18500, 'views': 64, 'saves': 4,
            'likes': 3, 'interested_buyers': 3, 'state': 'active'},
        {'id': 'l5', 'name': 'HP EliteBook 840 G6', 'price': 45000, 'views': 41, 'saves': 3,
            'likes': 1, 'interested_buyers': 2, 'state': 'active'},
        {'id': 'l6', 'name': 'Oraimo FreePods 4', 'price': 3200, 'views': 22, 'saves': 1,
            'likes': 1, 'interested_buyers': 1, 'state': 'active'},
      ],
      'advice': {
        'positives': [
          {'code': 'rating_high', 'title': 'Buyers rate this shop highly',
              'detail': '8.4/10 from 6 reviews. Keep the photos and descriptions as they are.', 'severity': 0},
          {'code': 'visits_up', 'title': 'More people are finding the shop',
              'detail': '46 visits, 48% more than the previous period.', 'severity': 0},
        ],
        'negatives': [
          {'code': 'orders_waiting', 'title': 'Buyers are waiting for your answer',
              'detail': '1 order request older than a day with no reply.', 'severity': 5},
          {'code': 'saves_no_chats', 'title': 'Saved, but not bought',
              'detail': '9 saves and fewer chats. That gap is usually price - review the top product\'s.',
              'severity': 2},
        ],
      },
      'orders': {
        'enabled': true,
        'accepting': true,
        'kpis': {
          'requests': _kpi(14, 9),
          'accepted': _kpi(11, 8),
          'confirmed': _kpi(8, 5),
          'completed': _kpi(6, 4),
          'cart_additions': _kpi(23, 15),
        },
        'completed_value_minor': 18450000,
        'rates': [
          {'key': 'view_to_request', 'numerator': 14, 'denominator': 138, 'percent': 10.1},
          {'key': 'request_to_acceptance', 'numerator': 11, 'denominator': 14, 'percent': 78.6},
          {'key': 'acceptance_to_confirmation', 'numerator': 8, 'denominator': 11, 'percent': 72.7},
          {'key': 'confirmed_to_completed', 'numerator': 6, 'denominator': 8, 'percent': 75.0},
          {'key': 'completion_rate', 'numerator': 6, 'denominator': 14, 'percent': 42.9},
        ],
        'pipeline': {'awaiting_store': 2, 'stale_requests': 1, 'to_fulfil': 1},
        'definitions': {
          'requests': 'Order requests buyers sent. A request is not a sale.',
          'cohort_note': 'Each stage is counted when it happened in the period, so later stages '
              'can include requests sent before it began.',
        },
      },
      'generated_at': DateTime.now().toIso8601String(),
    };
  }

  Map<String, dynamic> _product(String id, String name, String state, String art,
          {double price = 1000,
          String fee = 'free',
          bool needsPayment = false,
          String? paidUntil,
          String condition = 'new',
          int views = 0,
          List<Map<String, String>> issues = const [],
          bool tracked = false,
          int? available,
          int quantity = 1}) =>
      {
        'id': id,
        'seller_id': 'u1',
        'name': name,
        'category': 'Electronics',
        'condition': condition,
        'price': price,
        'lat': -1.28,
        'lng': 36.8,
        'listing_type': 'direct',
        'status': switch (state) { 'in_deal' => 'pending', 'sold' => 'completed', _ => 'active' },
        'views': views,
        'photos': [
          if (artBase != null)
            {'id': '$id-p', 'thumb': '$artBase$art', 'medium': '$artBase$art', 'large': '$artBase$art'},
        ],
        'cover': null,
        'quantity': quantity,
        'created_at': _at(Duration(days: int.parse(id.substring(1)))),
        'store_id': 's1',
        'store_slug': 'clanix',
        'store_name': 'Clanix Electronics',
        'store_state': state,
        'stock_tracked': tracked,
        'available_quantity': available,
        'listing_fee': {
          'status': fee,
          'live': state == 'live',
          'paid_until': paidUntil,
          'needs_payment': needsPayment,
        },
        'health': {'issues': issues},
      };

  List<Map<String, dynamic>> _products() => [
        _product('l1', 'Samsung Galaxy A15 128GB', 'live', 'electronics/phones',
            price: 18500, views: 64, tracked: true, available: 4, quantity: 4),
        _product('l2', 'Oraimo 65W Fast Charger', 'hidden', 'electronics/power-charging',
            price: 1850, fee: 'unpaid', needsPayment: true, views: 12),
        _product('l3', 'iPhone 12 64GB (Refurbished)', 'in_deal', 'electronics/tablets',
            price: 52000, condition: 'refurbished', views: 37),
        _product('l5', 'HP EliteBook 840 G6', 'live', 'electronics/laptops-tablets',
            price: 45000, condition: 'used', views: 41,
            issues: [{'code': 'short_description', 'label': 'Description is too short to answer questions',
                'fix': 'details'}]),
        _product('l6', 'Oraimo FreePods 4', 'live', 'electronics/audio',
            price: 3200, fee: 'ending', needsPayment: true,
            paidUntil: DateTime.now().add(const Duration(days: 2)).toIso8601String(), views: 22),
        _product('l4', 'PlayStation 5 Slim', 'sold', 'gaming/consoles', price: 68000, views: 58),
      ];

  http.Response _manage(http.Request r) {
    final state = r.url.queryParameters['state'];
    final all = _products();
    final counts = {
      for (final s in ['live', 'hidden', 'in_deal', 'sold', 'archived'])
        s: all.where((p) => p['store_state'] == s).length,
    };
    final limit = int.tryParse(r.url.queryParameters['limit'] ?? '') ?? 20;
    return fixtureJson({
      'items': [for (final p in all) if (state == null || p['store_state'] == state) p].take(limit).toList(),
      'counts': {...counts, 'all': all.length},
    });
  }

  Map<String, dynamic> _summary(String id, String ref, String buyer, String status, String label,
          {required String first, int items = 1, int total = 0, bool needsAction = false,
          required Duration ago, Duration? expiresIn, bool problem = false, bool isFinal = false}) =>
      {
        'id': id,
        'reference': ref,
        'status': status,
        'status_label': label,
        'open': !['completed', 'declined', 'cancelled', 'expired'].contains(status),
        'needs_action': needsAction,
        'item_count': items,
        'first_item': first,
        'currency': 'KES',
        'total_minor': total,
        'final': isFinal,
        'fulfilment': 'delivery',
        'created_at': _at(ago + const Duration(hours: 3)),
        'updated_at': _at(ago),
        if (expiresIn != null) 'expires_at': DateTime.now().toUtc().add(expiresIn).toIso8601String(),
        'buyer_name': buyer,
        'problem_reported': problem,
      };

  List<Map<String, dynamic>> _orders() => [
        _summary('o1', 'BK-1042', 'Amina Wanjiku', 'submitted', 'New order request',
            first: 'Samsung Galaxy A15 128GB', items: 2, total: 2035000, needsAction: true,
            ago: const Duration(minutes: 38), expiresIn: const Duration(hours: 9)),
        _summary('o2', 'BK-1039', 'Brian Otieno', 'submitted', 'New order request',
            first: 'Oraimo FreePods 4', total: 320000, needsAction: true,
            ago: const Duration(hours: 26), expiresIn: const Duration(hours: 2)),
        _summary('o3', 'BK-1036', 'Faith Njeri', 'confirmed', 'Confirmed - prepare it',
            first: 'HP EliteBook 840 G6', total: 4500000, needsAction: true, isFinal: true,
            ago: const Duration(hours: 5)),
        _summary('o4', 'BK-1031', 'Kevin Mwangi', 'awaiting_buyer_confirmation', 'Waiting for the buyer to confirm',
            first: 'PlayStation 5 Slim', total: 6830000, ago: const Duration(hours: 30)),
        _summary('o5', 'BK-1027', 'Grace Achieng', 'completed', 'Received by the buyer',
            first: 'Oraimo 65W Fast Charger', items: 3, total: 555000, isFinal: true,
            ago: const Duration(days: 3)),
      ];

  Map<String, dynamic> _ordersSummary() => {
        'counts': {
          'needs_action': 3, 'awaiting_buyer': 1, 'ready_or_dispatched': 0, 'completed': 6,
          'closed': 2, 'new': 2, 'to_fulfil': 1, 'open': 4, 'all': 12,
          'by_status': {'submitted': 2, 'confirmed': 1},
        },
        'pipeline': {'awaiting_store': 2},
        'unread': 2,
        'accepting_orders': true,
      };

  Map<String, dynamic> _item(String id, String listing, String name, int qty, int unitMinor,
          {bool tracked = false, int? onHand}) =>
      {
        'id': id,
        'listing_id': listing,
        'name': name,
        'price_unit': null,
        'image': null,
        'requested_quantity': qty,
        'requested_unit_price_minor': unitMinor,
        'requested_line_total_minor': qty * unitMinor,
        'proposed_quantity': null,
        'proposed_unit_price_minor': null,
        'final_quantity': null,
        'final_unit_price_minor': null,
        'quantity': qty,
        'unit_price_minor': unitMinor,
        'line_total_minor': qty * unitMinor,
        'changed': false,
        'removed': false,
        'stock_tracked': tracked,
        'stock_on_hand': onHand,
        'stock_available': onHand,
        'reserved_quantity': 0,
        'stock_state': 'none',
      };

  Map<String, dynamic> _order() => {
        'id': 'o1',
        'reference': 'BK-1042',
        'role': 'seller',
        'status': 'submitted',
        'status_label': 'New order request',
        'open': true,
        'store': {'id': 's1', 'name': 'Clanix Electronics', 'slug': 'clanix',
            'url': 'https://broka.co.ke/store/clanix'},
        'currency': 'KES',
        'items': [
          _item('i1', 'l1', 'Samsung Galaxy A15 128GB', 1, 1850000, tracked: true, onHand: 4),
          _item('i2', 'l2', 'Oraimo 65W Fast Charger', 1, 185000),
        ],
        'totals': {
          'requested_subtotal_minor': 2035000,
          'seller_subtotal_minor': null,
          'delivery_fee_minor': null,
          'total_minor': null,
          'display_total_minor': 2035000,
          'final': false,
        },
        'fulfilment': {
          'method': 'delivery',
          'requested_method': 'delivery',
          'address': 'Kilimani, Argwings Kodhek Rd',
          'contact_phone': '+254712345678',
          'note': null,
          'dispatch_note': null,
        },
        'buyer_note': 'Please call when you are at the gate.',
        'seller_note': null,
        'decline_reason': null,
        'cancel_reason': null,
        'cancelled_by': null,
        'problem': null,
        'revision': 0,
        'expires_at': DateTime.now().toUtc().add(const Duration(hours: 9)).toIso8601String(),
        'expiry_stage': 'seller_response',
        'allowed_actions': ['accept', 'propose', 'decline'],
        'payment': {
          'arrangement': null,
          'arrangement_label': null,
          'provider': null,
          'reports': [],
          'summary': {
            'label': 'No payment reported yet',
            'awaiting_external_confirmation': false,
            'status_note': null,
            'verified': false,
          },
          'can_choose': false,
          'allowed_reports': [],
          'notice': 'BROKA does not receive, hold, verify or release payments for store orders. '
              'These are reports made by the buyer or the store, not confirmations from BROKA or from '
              'any payment provider.',
        },
        'events': [
          {
            'id': 'e1',
            'kind': 'submitted',
            'label': 'Order request sent',
            'actor_role': 'buyer',
            'from_status': null,
            'to_status': 'submitted',
            'revision': 0,
            'detail': null,
            'created_at': _at(const Duration(minutes: 38)),
          },
        ],
        'created_at': _at(const Duration(minutes: 38)),
        'updated_at': _at(const Duration(minutes: 38)),
        'buyer': {'name': 'Amina Wanjiku', 'phone_verified': true},
        'attribution': {'surface': 'web', 'source': 'whatsapp', 'campaign': null},
      };

  Map<String, dynamic> _reviews() => {
        'summary': {'average': 4.7, 'count': 6, 'distribution': {'5': 5, '4': 1}},
        'reviews': [
          {'id': 'r1', 'rating': 5, 'comment': 'Phone was genuine and delivered the same day.',
              'reviewer_name': 'Peter K.', 'created_at': _at(const Duration(hours: 20))},
          {'id': 'r2', 'rating': 4, 'comment': 'Good laptop, a small scratch they told me about first.',
              'reviewer_name': 'Lucy W.', 'created_at': _at(const Duration(days: 4))},
        ],
      };

  http.Response _route(http.Request r) {
    final p = r.url.path;
    return switch ('${r.method} $p') {
      'GET /stores/mine' => fixtureJson(_store()),
      'GET /stores/s1/stats' => fixtureJson({
          'days': 7,
          'visits': {'total': 46, 'by_day': [], 'by_source': {}, 'by_surface': {}},
          'shares': {'total': 12, 'by_channel': {}},
        }),
      'GET /stores/s1/insights' => fixtureJson(_insights(int.tryParse(r.url.queryParameters['days'] ?? '') ?? 7)),
      'GET /stores/s1/manage/listings' => _manage(r),
      'GET /stores/s1/categories' => fixtureJson([
          {'name': 'Electronics', 'count': 5},
          {'name': 'Gaming', 'count': 1},
        ]),
      'GET /stores/s1/orders' => _ordersPage(r),
      'GET /stores/s1/orders/summary' => fixtureJson(_ordersSummary()),
      'GET /stores/s1/reviews' => fixtureJson(_reviews()),
      'GET /orders/o1' => fixtureJson(_order()),
      'POST /orders/notifications/read' => fixtureJson({'marked': 1, 'unread': 1}),
      'GET /stores/s1/marketing/campaigns' => fixtureJson({'items': [], 'total': 0}),
      'POST /stores/s1/marketing/campaigns' => fixtureJson(_campaign(r)),
      'POST /stores/s1/marketing/zeno/turn' => fixtureJson(_zenoReply(r)),
      'POST /stores/s1/manage/listings/bulk' => fixtureJson({
          'archived': (jsonDecode(r.body) as Map)['listing_ids'],
          'already_archived': [],
        }),
      _ => fixtureJson({'detail': 'no route ${r.method} $p'}, 404),
    };
  }

  /// One group of orders, as the server filters it: the group, then the
  /// words searched for (reference, buyer or first product), then the page.
  http.Response _ordersPage(http.Request r) {
    final q = r.url.queryParameters;
    final group = q['group'] ?? 'needs_action';
    final words = q['q']?.toLowerCase();
    final limit = int.tryParse(q['limit'] ?? '') ?? 20;
    final matching = [
      for (final o in _orders())
        if (switch (group) {
              'all' => true,
              'needs_action' => o['needs_action'] == true,
              'awaiting_buyer' => o['status'] == 'awaiting_buyer_confirmation',
              'completed' => o['status'] == 'completed',
              _ => false,
            } &&
            (words == null ||
                '${o['reference']} ${o['buyer_name']} ${o['first_item']}'.toLowerCase().contains(words)))
          o,
    ];
    return fixtureJson({'items': matching.take(limit).toList(), 'total': matching.length});
  }

  /// A saved campaign, echoing what was asked for.
  Map<String, dynamic> _campaign(http.Request r) {
    final asked = jsonDecode(r.body) as Map<String, dynamic>;
    final platforms = [for (final p in asked['platforms'] as List) '$p'];
    return {
      'id': 'c1',
      'title': asked['title'] ?? 'Clanix Electronics',
      'objective': asked['objective'],
      'tone': asked['tone'] ?? 'friendly',
      'language': asked['language'] ?? 'en',
      'product_ids': asked['product_ids'] ?? const [],
      'products': const [],
      'platforms': platforms,
      'status': 'draft',
      'link_token': 'tok1',
      'links': {for (final p in platforms) p: 'https://broka.co.ke/store/clanix?via=$p&c=tok1'},
      'store_url': 'https://broka.co.ke/store/clanix?via=direct&c=tok1',
      'creatives': const [],
      'plan': const [],
      'events': {
        'by_kind': const <String, int>{},
        'by_platform': const <String, int>{},
        'measured': const <String>[],
        'not_measured': const <String>[],
      },
      'generation': {'provider': 'template', 'fallback': true},
      'created_at': _at(Duration.zero),
      'updated_at': _at(Duration.zero),
    };
  }

  /// Zeno's answer to a question: a short reply that repeats it.
  Map<String, dynamic> _zenoReply(http.Request r) {
    final message = (jsonDecode(r.body) as Map)['message'];
    final text = 'About "$message": start with the Samsung Galaxy A15.';
    return {
      'reply': text,
      'source': 'model',
      'provider': 'gemini',
      'available': true,
      'fallback_reason': null,
      'sections': [
        {'kind': 'text', 'title': '', 'text': text, 'items': <String>[]},
      ],
      'platform': null,
      'products': const [],
      'actions': const [],
    };
  }
}
