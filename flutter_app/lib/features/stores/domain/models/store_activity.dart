// The Overview's recent activity: the store's newest order requests (when
// it takes orders) and its newest reviews, as two requests answered them
// (GET /stores/{id}/orders?group=all&sort=updated and GET
// /stores/{id}/reviews). New products come from the owner's product list,
// which the dashboard already reads.
//
// A part that could not be loaded is null - unknown - and never an empty
// list, which would say "no orders" or "no reviews" about a store that may
// well have them.
import '../../../reviews/domain/models/review.dart';
import 'store_order.dart';

class StoreActivity {
  const StoreActivity({this.orders, this.reviews});

  /// Newest updated first. Null: orders are off, or they did not load.
  final List<StoreOrderSummary>? orders;

  /// Newest first. Null: they did not load.
  final List<SellerReview>? reviews;

  bool get complete => orders != null && reviews != null;

  factory StoreActivity.fromJson(Map<String, dynamic> j) {
    final orders = j['orders'];
    final reviews = j['reviews'];
    return StoreActivity(
      orders: orders is Map ? StoreOrdersPage.fromJson(orders.cast<String, dynamic>()).items : null,
      reviews: reviews is Map
          ? [
              for (final r in reviews['reviews'] as List? ?? const [])
                if (r is Map) SellerReview.fromJson(r.cast<String, dynamic>()),
            ]
          : null,
    );
  }
}
