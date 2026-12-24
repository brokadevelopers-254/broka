// BROKA — Stores Repository
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import '../../../../core/cache/screen_cache.dart';
import '../../../../core/network/api_client.dart';
import '../../../../services/api_service.dart';
import '../../../../core/utils/result.dart';
import '../../../listings/domain/models/listing.dart';
import '../../domain/models/marketing_sidekick.dart';
import '../../domain/models/store.dart';
import '../../domain/models/store_activity.dart';
import '../../domain/models/store_insights.dart';
import '../../domain/models/store_billing.dart';
import '../../domain/models/store_campaign.dart';
import '../../domain/models/store_order.dart';
import '../../domain/models/store_product.dart';
import '../../domain/models/store_reviews.dart';
import '../../domain/order_attention.dart';
import '../../../../core/errors/user_facing_error.dart';

/// Store catalogue sort orders the backend accepts.
enum StoreSort {
  featured('featured', 'Recommended'),
  newest('newest', 'Newest'),
  priceLow('price_low', 'Price: low to high'),
  priceHigh('price_high', 'Price: high to low');

  const StoreSort(this.value, this.label);
  final String value;
  final String label;
}

/// The storefront's price filter: a band of prices, as shops offer them.
enum StorePriceBand {
  under1k('Under 1K', null, 1000),
  to5k('1K – 5K', 1000, 5000),
  to20k('5K – 20K', 5000, 20000),
  to100k('20K – 100K', 20000, 100000),
  over100k('100K+', 100000, null);

  const StorePriceBand(this.label, this.min, this.max);
  final String label;
  final double? min;
  final double? max;
}

/// One independent escrow provider a buyer may pay on the provider's own site.
class EscrowProviderOption {
  const EscrowProviderOption({
    required this.id,
    required this.name,
    required this.websiteUrl,
    required this.domain,
  });

  final String id;
  final String name;
  final String websiteUrl;
  final String domain;
}

class StoresRepository {
  final ApiClient _client;
  StoresRepository({ApiClient? client}) : _client = client ?? apiClient;

  /// Runs [call], turning every failure into a [Failure] whose message can
  /// be shown to the person as-is.
  Future<Result<T>> _guard<T>(Future<T> Function() call) async {
    try {
      return Success(await call());
    } on ApiException catch (e) {
      return Failure(sanitizeErrorText(e.message), statusCode: e.statusCode);
    } on SocketException {
      return const Failure(
          "You're offline. Check your connection and try again.");
    } on TimeoutException {
      return const Failure('BROKA is taking too long to answer. Try again.');
    } on http.ClientException {
      return const Failure("Couldn't reach BROKA. Try again.");
    } catch (e) {
      return Failure(userFacingError(e));
    }
  }

  /// Browse active stores. With [lat]/[lng] every store carries
  /// distanceKm/distanceLabel ('6 km from you'); with [nearestFirst] nearest
  /// first for 'Stores near you'; with [maxDistanceKm] only nearby stores.
  Future<Result<List<Store>>> listStores({
    String? search,
    String? category,
    String? county,
    String? subcounty,
    int limit = 20,
    int offset = 0,
    double? lat,
    double? lng,
    double? maxDistanceKm,
    bool nearestFirst = false,
    // The page as sent, for the directory's saved copy (saveDirectory).
    void Function(List<Map<String, dynamic>> raw)? onRaw,
  }) =>
      _guard(() async {
        final data = await _client.get('/stores', queryParams: {
          if (search != null && search.isNotEmpty) 'search': search,
          if (category != null) 'category': category,
          if (county != null) 'county': county,
          if (subcounty != null) 'subcounty': subcounty,
          'limit': limit.toString(),
          'offset': offset.toString(),
          if (lat != null) 'lat': lat.toString(),
          if (lng != null) 'lng': lng.toString(),
          if (maxDistanceKm != null)
            'max_distance_km': maxDistanceKm.toString(),
          if (nearestFirst) 'nearest_first': 'true',
        }) as List;
        final raw = data.cast<Map<String, dynamic>>();
        final stores = raw.map(Store.fromJson).toList();
        onRaw?.call(raw);
        return stores;
      });

  CacheKey _directoryKey() =>
      CacheKey.forUser(CacheFeature.storeDirectory, ApiService.currentUserId);

  /// The directory as it last opened with no search or filter - its stores
  /// and the "near you" rail - without asking the server. Null: nothing
  /// saved (or past CachePolicies.storeDirectory's keepFor).
  Future<
      ({
        List<Store> stores,
        List<Store> nearby,
        DateTime fetchedAt,
        bool fresh
      })?> savedDirectory() async {
    final e = await ScreenCache.instance
        .read(_directoryKey(), CachePolicies.storeDirectory);
    final data = e?.data;
    if (e == null || data is! Map) return null;
    List<Store> parse(Object? list) {
      if (list is! List) return const [];
      final out = <Store>[];
      for (final j in list) {
        if (j is! Map) continue;
        try {
          out.add(Store.fromJson(Map<String, dynamic>.from(j)));
        } catch (_) {
          // One shop the model can't read is skipped, not the whole copy.
        }
      }
      return out;
    }

    final stores = parse(data['stores']);
    if (stores.isEmpty) return null;
    return (
      stores: stores,
      nearby: parse(data['nearby']),
      fetchedAt: e.fetchedAt,
      fresh: e.isFresh
    );
  }

  /// Saves the unfiltered directory, as [listStores] sent it ([stores] and
  /// [nearby] are its onRaw pages), less large inline pictures.
  Future<void> saveDirectory(List<Map<String, dynamic>> stores,
          List<Map<String, dynamic>> nearby) =>
      ScreenCache.instance.write(_directoryKey(), {
        'stores': [for (final s in stores) stripLargeInlineMedia(s)],
        'nearby': [for (final s in nearby) stripLargeInlineMedia(s)],
      });

  /// Creates the store. The payload is sent as given, so `public_phone`
  /// rides along on create (and `null` on update clears it).
  Future<Result<Store>> createStore(Map<String, dynamic> payload) => _guard(
      () async => Store.fromJson(await _client.post('/stores', payload)));

  Future<Result<Store>> getStore(String storeId) =>
      _guard(() async => Store.fromJson(await _client.get('/stores/$storeId')));

  Future<Result<Store>> getStoreBySlug(String slug) => _guard(
      () async => Store.fromJson(await _client.get('/stores/slug/$slug')));

  /// Success(null) - not a Failure - when the signed-in user has no store
  /// yet, which is the normal state for most accounts.
  CacheKey _myStoreKey() =>
      CacheKey.forUser(CacheFeature.storeSummary, ApiService.currentUserId);
  CacheKey _statsKey(String storeId, int days) => CacheKey.forUser(
      CacheFeature.storeStats,
      ApiService.currentUserId,
      {'store': storeId, 'days': days});

  /// Fetches the caller's store (null: none yet) and saves it on the phone
  /// for [savedMyStore].
  Future<Result<Store?>> getMyStore() => _guard(() async {
        final data = await ScreenCache.instance.fetch(
            _myStoreKey(), () => _client.get('/stores/mine'),
            persist: (d) =>
                d is Map<String, dynamic> ? stripLargeInlineMedia(d) : d);
        return data == null
            ? null
            : Store.fromJson(data as Map<String, dynamic>);
      });

  /// The caller's store as last fetched on this phone - `store` null when
  /// they had none - without asking the server. Null: nothing saved.
  Future<({Store? store, DateTime fetchedAt, bool fresh})?>
      savedMyStore() async {
    final e = await ScreenCache.instance
        .read(_myStoreKey(), CachePolicies.storeSummary);
    if (e == null) return null;
    final data = e.data;
    try {
      final store =
          data is Map ? Store.fromJson(Map<String, dynamic>.from(data)) : null;
      if (data != null && store == null) return null;
      return (store: store, fetchedAt: e.fetchedAt, fresh: e.isFresh);
    } catch (_) {
      return null;
    }
  }

  /// The saved week of visits and shares for [storeId].
  Future<({StoreStats stats, bool fresh})?> savedStats(String storeId,
      {int days = 7}) async {
    final e = await ScreenCache.instance
        .read(_statsKey(storeId, days), CachePolicies.storeStats);
    final data = e?.data;
    if (e == null || data is! Map) return null;
    try {
      return (
        stats: StoreStats.fromJson(Map<String, dynamic>.from(data)),
        fresh: e.isFresh
      );
    } catch (_) {
      return null;
    }
  }

  /// Updates one part of the store. `public_phone: null` is kept in the
  /// JSON body so the owner can clear a previously published number.
  Future<Result<Store>> updateStore(
          String storeId, Map<String, dynamic> payload) =>
      _guard(() async =>
          Store.fromJson(await _client.patch('/stores/$storeId', payload)));

  Future<Result<Store>> setStoreStatus(String storeId, bool isActive) =>
      _guard(() async => Store.fromJson(await _client
          .post('/stores/$storeId/status', {'is_active': isActive})));

  /// Deletes the caller's store: the shop and its link go dark, and its
  /// products are archived (cancelled) rather than deleted. See
  /// StoreService.delete_store on the backend.
  Future<Result<int>> deleteStore(String storeId) => _guard(() async {
        final data =
            await _client.delete('/stores/$storeId') as Map<String, dynamic>;
        return (data['archived_listings'] as num?)?.toInt() ?? 0;
      });

  /// A store's catalogue, in the same card format as Home - render with
  /// ProductCard.
  Future<Result<List<BrokaListing>>> getStoreListings(
    String storeId, {
    int limit = 20,
    int offset = 0,
    String? search,
    String? category,
    String? subcategoryId,
    StoreSort sort = StoreSort.featured,
    String? condition,
    StorePriceBand? price,
  }) =>
      _guard(() async {
        final data =
            await _client.get('/stores/$storeId/listings', queryParams: {
          'limit': limit.toString(),
          'offset': offset.toString(),
          if (search != null && search.trim().isNotEmpty)
            'search': search.trim(),
          if (category != null) 'category': category,
          if (subcategoryId != null) 'subcategory_id': subcategoryId,
          if (sort != StoreSort.featured) 'sort': sort.value,
          if (condition != null) 'condition': condition,
          if (price?.min != null) 'min_price': price!.min!.toStringAsFixed(0),
          if (price?.max != null) 'max_price': price!.max!.toStringAsFixed(0),
        }) as List;
        return data
            .map((e) => BrokaListing.fromJson(e as Map<String, dynamic>))
            .toList();
      });

  /// One listing, as the product screen reads it - for a cart link's
  /// products (the web storefront's "check out in the app").
  Future<Result<BrokaListing>> getListing(String listingId) => _guard(() async {
        final data = await _client.get('/listings/$listingId');
        return BrokaListing.fromJson(data as Map<String, dynamic>);
      });

  /// Every product in the owner's store, in every state (live, hidden
  /// until its fee is paid, in a deal, sold), with how many are in each.
  /// Owner only. [state] null is all of them.
  Future<Result<StoreProductsPage>> getOwnerProducts(
    String storeId, {
    StoreProductState? state,
    String? search,
    String? category,
    String sort = 'newest',
    int limit = 20,
    int offset = 0,
  }) =>
      _guard(() async {
        Future<Object?> load() =>
            _client.get('/stores/$storeId/manage/listings', queryParams: {
              'limit': limit.toString(),
              'offset': offset.toString(),
              if (state != null) 'state': state.value,
              if (search != null && search.trim().isNotEmpty)
                'search': search.trim(),
              if (category != null && category.isNotEmpty) 'category': category,
              if (sort != 'newest') 'sort': sort,
            });
        // A first page without a search is saved (savedOwnerProducts); a
        // later page or a search is asked for as before.
        final key = (offset == 0 && (search == null || search.trim().isEmpty))
            ? _ownerProductsKey(storeId,
                state: state, category: category, sort: sort, limit: limit)
            : null;
        final data = (key == null
            ? await load()
            : await ScreenCache.instance.fetch(key, load,
                persist: (d) => d is Map<String, dynamic>
                    ? stripLargeInlineMedia(d)
                    : d)) as Map<String, dynamic>;
        return _productsPage(data);
      });

  static StoreProductsPage _productsPage(Map<String, dynamic> data) =>
      StoreProductsPage(
        items: [
          for (final e in data['items'] as List? ?? const [])
            StoreProduct.fromJson(Map<String, dynamic>.from(e as Map)),
        ],
        counts: StoreProductCounts.fromJson(
            (data['counts'] as Map?)?.cast<String, dynamic>() ?? const {}),
      );

  CacheKey _ownerProductsKey(String storeId,
          {StoreProductState? state,
          String? category,
          String sort = 'newest',
          int limit = 20}) =>
      CacheKey.forUser(CacheFeature.storeProducts, ApiService.currentUserId, {
        'store': storeId,
        'state': state?.value,
        'category': (category == null || category.isEmpty) ? null : category,
        'sort': sort,
        'limit': limit,
      });

  /// The first page of the owner's products (no search) as last fetched on
  /// this phone, without asking the server - the store dashboard's
  /// Products tab and the Overview's counts open from it.
  Future<({StoreProductsPage page, bool fresh})?> savedOwnerProducts(
    String storeId, {
    StoreProductState? state,
    String? category,
    String sort = 'newest',
    int limit = 20,
  }) async {
    final e = await ScreenCache.instance.read(
        _ownerProductsKey(storeId,
            state: state, category: category, sort: sort, limit: limit),
        CachePolicies.storeProducts);
    final data = e?.data;
    if (e == null || data is! Map) return null;
    try {
      return (
        page: _productsPage(Map<String, dynamic>.from(data)),
        fresh: e.isFresh
      );
    } catch (_) {
      return null;
    }
  }

  /// The store dashboard in one request: rating, rank, period KPIs, daily
  /// series, sources, top products and advice (GET /stores/{id}/insights).
  /// Owner only - the server refuses any other caller, so a failure here is
  /// either offline or not the owner.
  ///
  /// Saved on the phone (savedInsights), so the dashboard opens on the last
  /// numbers instead of a spinner and a request.
  Future<Result<StoreInsights>> getInsights(String storeId, {int days = 7}) =>
      _guard(() async {
        final key = _insightsKey(storeId, days);
        final data = await ScreenCache.instance.fetch(
            key,
            () => _client.get(
                  '/stores/$storeId/insights',
                  queryParams: {'days': days.toString()},
                ));
        final encoded = jsonEncode(data);
        _insightsUnchanged[key.value] = _lastInsights[key.value] == encoded;
        _lastInsights[key.value] = encoded;
        return StoreInsights.fromJson(data as Map<String, dynamic>);
      });

  // The last insights answer per store and period this session, to tell
  // the performance card whether its refresh brought anything new.
  final Map<String, String> _lastInsights = {};
  final Map<String, bool> _insightsUnchanged = {};

  /// True when the last [getInsights] for this store and period answered
  /// exactly what the one before it did. The card's self-refresh slows
  /// down while nothing is happening (StorePerformanceSection).
  bool insightsUnchanged(String storeId, {int days = 7}) =>
      _insightsUnchanged[_insightsKey(storeId, days).value] ?? false;

  CacheKey _insightsKey(String storeId, int days) => CacheKey.forUser(
      CacheFeature.storeInsights,
      ApiService.currentUserId,
      {'store': storeId, 'days': days});

  /// The dashboard's numbers as last fetched on this phone.
  Future<({StoreInsights insights, bool fresh})?> savedInsights(String storeId,
      {int days = 7}) async {
    final e = await ScreenCache.instance
        .read(_insightsKey(storeId, days), CachePolicies.storeInsights);
    final data = e?.data;
    if (e == null || data is! Map) return null;
    try {
      return (
        insights: StoreInsights.fromJson(Map<String, dynamic>.from(data)),
        fresh: e.isFresh
      );
    } catch (_) {
      return null;
    }
  }

  CacheKey _categoriesKey(String storeId) => CacheKey.forUser(
      CacheFeature.storeProducts,
      ApiService.currentUserId,
      {'store': storeId, 'categories': 1});

  /// The categories the store has products in, biggest first. From the
  /// saved copy while it is current, unless [forceRefresh].
  Future<Result<List<StoreCategoryCount>>> getStoreCategories(String storeId,
          {bool forceRefresh = false}) =>
      _guard(() async {
        List<StoreCategoryCount> parse(Object? data) => [
              for (final e in data as List)
                StoreCategoryCount.fromJson(
                    Map<String, dynamic>.from(e as Map)),
            ];
        final key = _categoriesKey(storeId);
        if (!forceRefresh) {
          final saved =
              await ScreenCache.instance.read(key, CachePolicies.storeProducts);
          if (saved != null && saved.isFresh && saved.data is List) {
            try {
              return parse(saved.data);
            } catch (_) {}
          }
        }
        return parse(await ScreenCache.instance
            .fetch(key, () => _client.get('/stores/$storeId/categories')));
      });

  /// A store's buyer reviews and the owner's published standing. Public:
  /// the store page shows them to anyone, signed in or not.
  Future<Result<StoreReviews>> getStoreReviews(
    String storeId, {
    int limit = 20,
    int offset = 0,
  }) =>
      _guard(() async => StoreReviews.fromJson(await _client.get(
            '/stores/$storeId/reviews',
            queryParams: {
              'limit': limit.toString(),
              'offset': offset.toString()
            },
          ) as Map<String, dynamic>));

  /// The setup wizard's live check of a link name.
  Future<Result<LinkNameCheck>> checkLinkName(String name) =>
      _guard(() async => LinkNameCheck.fromJson(await _client
          .get('/stores/name-available', queryParams: {'name': name})));

  /// Emails a code to [email] to prove the store owner receives mail
  /// there. Returns the code itself only on development servers.
  Future<Result<String?>> requestEmailCode(String email) => _guard(() async {
        final data =
            await _client.post('/stores/email/request-code', {'email': email});
        return (data as Map?)?['debug_code'] as String?;
      });

  /// Checks the emailed code; returns the token that proves the address
  /// when the store is saved (`business_email_token`).
  Future<Result<String>> verifyEmailCode(String email, String code) =>
      _guard(() async {
        final data = await _client
            .post('/stores/email/verify', {'email': email, 'code': code});
        return (data as Map)['email_verify_token'] as String;
      });

  /// Tells the backend this store was opened, for the owner's visit
  /// counts. Fire-and-forget: failures are ignored.
  Future<void> recordVisit(String storeId, {String? via}) async {
    try {
      await _client
          .post('/stores/$storeId/visit', {if (via != null) 'via': via});
    } catch (_) {}
  }

  /// Counts a share-button tap. Fire-and-forget.
  Future<void> recordShare(String storeId, String channel) async {
    try {
      await _client.post('/stores/$storeId/share', {'channel': channel});
    } catch (_) {}
  }

  /// Follows a store, or takes the follow back. Returns the button's new
  /// state and the count beside it, from the one response - the screen
  /// never re-reads the store to learn what it just did.
  Future<Result<StoreFollowState>> followStore(String storeId) =>
      _guard(() async => StoreFollowState.fromJson(await _client
          .post('/stores/$storeId/follow', const {}) as Map<String, dynamic>));

  Future<Result<StoreFollowState>> unfollowStore(String storeId) =>
      _guard(() async => StoreFollowState.fromJson(await _client
          .delete('/stores/$storeId/follow') as Map<String, dynamic>));

  /// Reports a store to BROKA's trust and safety team, as Store details on
  /// the web does (POST /stores/{id}/reports). Returns the team's message.
  Future<Result<String>> reportStore(String storeId,
          {required String category, required String description}) =>
      _guard(() async {
        final data = await _client.post('/stores/$storeId/reports',
            {'category': category, 'description': description});
        final message = data is Map ? data['message'] : null;
        return message is String && message.isNotEmpty
            ? message
            : 'Thank you. The BROKA team will review this report.';
      });

  /// The signed-in seller, for the setup wizard.
  Future<Result<StoreOwnerProfile>> getOwnerProfile() =>
      _guard(() async => StoreOwnerProfile.fromJson(
          await _client.get('/auth/me') as Map<String, dynamic>));

  Future<Result<StoreStats>> getStats(String storeId, {int days = 7}) =>
      _guard(() async => StoreStats.fromJson(await ScreenCache.instance.fetch(
              _statsKey(storeId, days),
              () => _client.get('/stores/$storeId/stats',
                  queryParams: {'days': days.toString()}))
          as Map<String, dynamic>));

  /// The owner's billing screen: their rate card and plan state, and - with
  /// [listings] - that size's priced periods. Owner only.
  Future<Result<StoreBillingQuote>> billingQuote(String storeId,
          {int? listings}) =>
      _guard(() async => StoreBillingQuote.fromJson(await _client.get(
            '/stores/$storeId/billing',
            queryParams: {
              if (listings != null) 'listings': listings.toString()
            },
          ) as Map<String, dynamic>));

  /// Sends the M-Pesa prompt for a store plan. [idempotencyKey] is the
  /// attempt's, so a retry after a timeout gets the prompt already sent,
  /// not a second one.
  Future<Result<StorePlanPayment>> payStorePlan({
    required String storeId,
    required int listings,
    required int months,
    required String phone,
    required String idempotencyKey,
  }) =>
      _guard(() async => StorePlanPayment.fromJson(await _client.post(
            '/stores/$storeId/billing/pay',
            {'listings': listings, 'months': months, 'phone_number': phone},
            headers: {'X-Idempotency-Key': idempotencyKey},
          ) as Map<String, dynamic>));

  Future<Result<StorePlanPayment>> storePaymentStatus(
          String storeId, String paymentId) =>
      _guard(() async => StorePlanPayment.fromJson(
          await _client.get('/stores/$storeId/billing/payments/$paymentId')
              as Map<String, dynamic>));

  /// Archives several of the store's products at once. The server validates
  /// every id against this store and its owner before changing any of them;
  /// anything it refused comes back in the failure message.
  Future<Result<int>> archiveProducts(
          String storeId, List<String> listingIds) =>
      _guard(() async {
        final data = await _client.post(
          '/stores/$storeId/manage/listings/bulk',
          {'action': 'archive', 'listing_ids': listingIds},
        ) as Map<String, dynamic>;
        // The server answers {archived: [ids], already_archived: [ids]}.
        return (data['archived'] as List?)?.length ?? 0;
      });

  // ── AI Marketing Studio ──────────────────────────────────────────────────
  //
  // Every call is owner-only on the server. Drafts never appear in a public
  // response; the campaign's tracked links are what a buyer sees.

  /// The owner's saved campaigns, newest first.
  Future<Result<(List<MarketingCampaign>, int)>> getCampaigns(
    String storeId, {
    int limit = 20,
    int offset = 0,
  }) =>
      _guard(() async {
        final data = await _client
            .get('/stores/$storeId/marketing/campaigns', queryParams: {
          'limit': limit.toString(),
          'offset': offset.toString(),
        }) as Map<String, dynamic>;
        return (
          [
            for (final c in data['items'] as List? ?? const [])
              MarketingCampaign.fromJson(c as Map<String, dynamic>),
          ],
          (data['total'] as num?)?.toInt() ?? 0,
        );
      });

  Future<Result<MarketingCampaign>> getCampaign(
          String storeId, String campaignId) =>
      _guard(() async => MarketingCampaign.fromJson(
          await _client.get('/stores/$storeId/marketing/campaigns/$campaignId')
              as Map<String, dynamic>));

  /// Creates a campaign. With [generate] false only the configuration is
  /// saved; generate later with [regenerateCampaign]. Product facts are read
  /// by the server from the seller's listings - this payload names ids.
  Future<Result<MarketingCampaign>> createCampaign(
    String storeId, {
    String? title,
    required String objective,
    List<String> productIds = const [],
    required List<String> platforms,
    String? audience,
    String tone = 'friendly',
    String language = 'en',
    String? instructions,
    String? cta,
    String? creativeFormat,
    bool generate = true,
  }) =>
      _guard(() async => MarketingCampaign.fromJson(await _client.post(
            '/stores/$storeId/marketing/campaigns',
            {
              if (title != null && title.trim().isNotEmpty)
                'title': title.trim(),
              'objective': objective,
              'product_ids': productIds,
              'platforms': platforms,
              if (audience != null && audience.trim().isNotEmpty)
                'audience': audience.trim(),
              'tone': tone,
              'language': language,
              if (instructions != null && instructions.trim().isNotEmpty)
                'instructions': instructions.trim(),
              if (cta != null && cta.trim().isNotEmpty) 'cta': cta.trim(),
              if (creativeFormat != null) 'creative_format': creativeFormat,
              'generate': generate,
            },
          ) as Map<String, dynamic>));

  Future<Result<MarketingCampaign>> updateCampaign(
    String storeId,
    String campaignId, {
    String? title,
    String? audience,
    String? instructions,
  }) =>
      _guard(() async => MarketingCampaign.fromJson(await _client.patch(
            '/stores/$storeId/marketing/campaigns/$campaignId',
            {
              if (title != null) 'title': title,
              if (audience != null) 'audience': audience,
              if (instructions != null) 'instructions': instructions,
            },
          ) as Map<String, dynamic>));

  Future<Result<MarketingCampaign>> regenerateCampaign(
          String storeId, String campaignId) =>
      _guard(() async => MarketingCampaign.fromJson(await _client.post(
          '/stores/$storeId/marketing/campaigns/$campaignId/regenerate',
          const {}) as Map<String, dynamic>));

  Future<Result<MarketingCampaign>> updateCreative(
    String storeId,
    String campaignId,
    String creativeId, {
    String? headline,
    String? body,
    String? cta,
    List<String>? hashtags,
  }) =>
      _guard(() async => MarketingCampaign.fromJson(await _client.patch(
            '/stores/$storeId/marketing/campaigns/$campaignId/creatives/$creativeId',
            {
              if (headline != null) 'headline': headline,
              if (body != null) 'body': body,
              if (cta != null) 'cta': cta,
              if (hashtags != null) 'hashtags': hashtags,
            },
          ) as Map<String, dynamic>));

  Future<Result<void>> deleteCampaign(String storeId, String campaignId) =>
      _guard(() async {
        await _client
            .delete('/stores/$storeId/marketing/campaigns/$campaignId');
      });

  /// Records that the seller downloaded or shared a creative. These are
  /// observed actions, never impressions.
  Future<Result<void>> recordCampaignEvent(
    String storeId,
    String campaignId, {
    required String kind,
    String? platform,
  }) =>
      _guard(() async {
        await _client.post(
          '/stores/$storeId/marketing/campaigns/$campaignId/events',
          {
            'kind': kind,
            if (platform != null && platform.isNotEmpty) 'platform': platform
          },
        );
      });

  // ── Store orders (backend api/domains/store_orders/) ─────────────────────
  //
  // The server decides every status, price and total, and answers each
  // action with the order as it now stands - the screen shows that answer,
  // never its own guess. A refused action (the buyer cancelled meanwhile,
  // an offer lapsed, stock ran short) comes back as a Failure whose
  // message says why.

  /// The store's orders in one group (StoreOrderGroup.value, or 'all').
  /// [sort] is one the backend knows (newest, updated, expiring,
  /// value_high...); omitted, it is the server's default, newest. Owner
  /// only.
  /// The store's orders: one group, received within [received] (the
  /// owner's own day boundaries, sent as instants), searched and sorted -
  /// all applied together by the server, with counts for the same dates.
  Future<Result<StoreOrdersPage>> getStoreOrders(
    String storeId, {
    String group = 'needs_action',
    String? search,
    String? sort,
    OrderDates? received,
    int limit = 20,
    int offset = 0,
  }) =>
      _guard(() async => StoreOrdersPage.fromJson(await _client.get(
            '/stores/$storeId/orders',
            queryParams: {
              'group': group,
              'limit': limit.toString(),
              'offset': offset.toString(),
              if (search != null && search.trim().isNotEmpty)
                'q': search.trim(),
              if (sort != null && sort != 'newest') 'sort': sort,
              ...?_receivedParams(received),
            },
          ) as Map<String, dynamic>));

  /// [received] as the API's half-open range: its start and its end, as UTC
  /// instants - the phone decides where the owner's day begins.
  static Map<String, String>? _receivedParams(OrderDates? received) => received == null
      ? null
      : {
          'created_from': received.start.toUtc().toIso8601String(),
          'created_to': received.end.toUtc().toIso8601String(),
        };

  CacheKey _activityKey(String storeId, bool withOrders) => CacheKey.forUser(
      CacheFeature.storeActivity,
      ApiService.currentUserId,
      {'store': storeId, 'orders': withOrders ? 1 : 0});

  /// The Overview's recent activity: the newest few orders (when the store
  /// takes them) and reviews, saved on the phone like the dashboard's
  /// other numbers ([savedActivity]). A part that fails is left out
  /// (null), not saved as empty; when both fail it is a Failure.
  Future<Result<StoreActivity>> getActivity(String storeId,
          {required bool withOrders}) =>
      _guard(() async {
        final data = await ScreenCache.instance
            .fetch(_activityKey(storeId, withOrders), () async {
          Object? error;
          Future<Object?> part(Future<Object?> Function() request) async {
            try {
              return await request();
            } catch (e) {
              error ??= e;
              return null;
            }
          }

          final orders = withOrders
              ? part(() => _client.get('/stores/$storeId/orders',
                      queryParams: {
                        'group': 'all',
                        'sort': 'updated',
                        'limit': '4',
                        'offset': '0',
                      }))
              : Future<Object?>.value(null);
          final reviews = part(() => _client.get('/stores/$storeId/reviews',
              queryParams: {'limit': '3', 'offset': '0'}));
          final answer = {'orders': await orders, 'reviews': await reviews};
          if (answer['reviews'] == null && (answer['orders'] == null || !withOrders)) {
            throw error ?? StateError('No activity');
          }
          return answer;
        });
        return StoreActivity.fromJson(Map<String, dynamic>.from(data as Map));
      });

  Future<({StoreActivity activity, bool fresh})?> savedActivity(String storeId,
      {required bool withOrders}) async {
    final e = await ScreenCache.instance
        .read(_activityKey(storeId, withOrders), CachePolicies.storeActivity);
    final data = e?.data;
    if (e == null || data is! Map) return null;
    try {
      return (
        activity: StoreActivity.fromJson(Map<String, dynamic>.from(data)),
        fresh: e.isFresh
      );
    } catch (_) {
      return null;
    }
  }

  /// The counts behind the Orders tab - within [received], when given - and
  /// the owner's unread updates.
  Future<Result<StoreOrdersOverview>> getStoreOrdersOverview(String storeId,
          {OrderDates? received}) =>
      _guard(() async => StoreOrdersOverview.fromJson(await _client.get(
          '/stores/$storeId/orders/summary',
          queryParams: _receivedParams(received)) as Map<String, dynamic>));

  /// The caller's order updates, newest first (GET /orders/notifications).
  /// Only a read: nothing here marks an update read - opening an order does.
  Future<Result<StoreOrderUpdates>> getOrderUpdates({bool unreadOnly = true, int limit = 50}) =>
      _guard(() async => StoreOrderUpdates.fromJson(await _client.get(
            '/orders/notifications',
            queryParams: {'unread_only': unreadOnly.toString(), 'limit': limit.toString()},
          ) as Map<String, dynamic>));

  /// What waits on this store now and what is new to its owner
  /// ([OrderAttention]): three reads, none of which changes anything - the
  /// orders waiting on the store (soonest deadline first), the server's
  /// counts, and the store's unread updates. A failure of any one is a
  /// failure: a popup is never drawn from half of the picture.
  Future<Result<OrderAttention>> getOrderAttention(String storeId) async {
    final results = await Future.wait<Object?>([
      getStoreOrders(storeId, group: 'needs_action', sort: 'expiring', limit: 3),
      getStoreOrdersOverview(storeId),
      getOrderUpdates(),
    ]);
    final page = results[0] as Result<StoreOrdersPage>;
    final overview = results[1] as Result<StoreOrdersOverview>;
    final updates = results[2] as Result<StoreOrderUpdates>;
    if (page is Failure<StoreOrdersPage>) return Failure(page.message);
    if (overview is Failure<StoreOrdersOverview>) return Failure(overview.message);
    if (updates is Failure<StoreOrderUpdates>) return Failure(updates.message);
    final p = (page as Success<StoreOrdersPage>).data;
    final o = (overview as Success<StoreOrdersOverview>).data;
    final u = (updates as Success<StoreOrderUpdates>).data;
    return Success(OrderAttention(
      storeId: storeId,
      waiting: p.total,
      newRequests: o.counts['new'] ?? 0,
      toPrepare: o.counts['to_fulfil'] ?? 0,
      orders: p.items,
      // The store's own: this account's updates as a buyer are another matter.
      updates: [for (final x in u.items) if (x.forStore && !x.read) x],
    ));
  }

  /// One order, as the caller (its store or its buyer) may see it.
  Future<Result<StoreOrder>> getOrder(String orderId) =>
      _guard(() async => StoreOrder.fromJson(
          await _client.get('/orders/$orderId') as Map<String, dynamic>));

  /// Live order cards for several chat bubbles in ONE request (POST
  /// /orders/chat-cards), replacing one GET /orders/{id} per card. Orders
  /// the caller is not a party to are simply absent from the map.
  Future<Result<Map<String, StoreOrder>>> getOrderChatCards(List<String> ids) =>
      _guard(() async {
        final clean = ids
            .map((id) => id.trim())
            .where((id) => id.isNotEmpty)
            .toSet()
            .take(50)
            .toList();
        if (clean.isEmpty) return <String, StoreOrder>{};
        final data = await _client.post('/orders/chat-cards', {'ids': clean});
        final raw = (data as Map?)?['cards'];
        final out = <String, StoreOrder>{};
        if (raw is Map) {
          for (final entry in raw.entries) {
            final v = entry.value;
            if (v is Map) {
              out['${entry.key}'] = StoreOrder.fromJson(v.cast<String, dynamic>());
            }
          }
        }
        return out;
      });

  /// Store owner approves one configured payment-deadline extension.
  Future<Result<StoreOrder>> approvePaymentExtension(String orderId) =>
      _orderAction(orderId, StoreOrderAction.approvePaymentExtension);

  /// Buyer asks the store for more payment time (never extends it alone).
  Future<Result<StoreOrder>> requestPaymentExtension(String orderId,
          {String? note}) =>
      _orderAction(orderId, StoreOrderAction.requestPaymentExtension, {
        if (note != null && note.trim().isNotEmpty) 'note': note.trim(),
      });

  /// Marks this order's updates read in the caller's own feed. Best-effort.
  Future<Result<int>> markOrderUpdatesRead(String orderId) => _guard(() async {
        final data = await _client
            .post('/orders/notifications/read', {'order_id': orderId});
        return ((data as Map?)?['marked'] as num?)?.toInt() ?? 0;
      });

  Future<Result<StoreOrder>> _orderAction(
          String orderId, StoreOrderAction action,
          [Map<String, dynamic> body = const {}]) =>
      _guard(() async => StoreOrder.fromJson(await _client.post(
          '/orders/$orderId/${action.path}', body) as Map<String, dynamic>));

  /// Accepts the request as the buyer asked it, optionally with a delivery
  /// charge (in cents) and handover details. With [confirmImmediately] the
  /// store accepts in one tap: stock is reserved and the buyer pays next,
  /// skipping the extra buyer-confirmation round trip.
  Future<Result<StoreOrder>> acceptOrder(String orderId,
          {int? deliveryFeeMinor,
          String? sellerNote,
          String? fulfilmentNote,
          bool confirmImmediately = false}) =>
      _orderAction(orderId, StoreOrderAction.accept, {
        if (deliveryFeeMinor != null) 'delivery_fee_minor': deliveryFeeMinor,
        if (_filled(sellerNote)) 'seller_note': sellerNote!.trim(),
        if (_filled(fulfilmentNote)) 'fulfilment_note': fulfilmentNote!.trim(),
        if (confirmImmediately) 'confirm_immediately': true,
      });

  /// Offers different quantities, prices or handover. Nothing goes ahead
  /// until the buyer accepts the changes.
  Future<Result<StoreOrder>> proposeOrderChanges(
    String orderId, {
    required List<ProposedOrderItem> items,
    String? fulfilment,
    int? deliveryFeeMinor,
    String? sellerNote,
  }) =>
      _orderAction(orderId, StoreOrderAction.propose, {
        'items': [for (final i in items) i.toJson()],
        if (fulfilment != null) 'fulfilment': fulfilment,
        if (deliveryFeeMinor != null) 'delivery_fee_minor': deliveryFeeMinor,
        if (_filled(sellerNote)) 'seller_note': sellerNote!.trim(),
      });

  /// Declines, with the reason the buyer is shown. [reasonCode] is one of
  /// the server's preset codes (out_of_stock, delivery_unavailable, other);
  /// the server supplies its own safe label when the note is empty.
  Future<Result<StoreOrder>> declineOrder(String orderId, String reason,
          {String? reasonCode}) =>
      _orderAction(orderId, StoreOrderAction.decline, {
        if (reason.trim().isNotEmpty) 'reason': reason.trim(),
        if (_filled(reasonCode)) 'reason_code': reasonCode!.trim(),
      });

  /// Records the buyer's preferred payment arrangement on an open order.
  Future<Result<StoreOrder>> chooseOrderPayment(String orderId,
          {required String arrangement, String? providerId}) =>
      _guard(() async => StoreOrder.fromJson(
              await _client.post('/orders/$orderId/payment-arrangement', {
            'arrangement': arrangement,
            if (arrangement == 'independent_escrow' && _filled(providerId))
              'provider_id': providerId!.trim(),
          }) as Map<String, dynamic>));

  /// How many order requests are still waiting for the store's first reply.
  /// Returns 0 on a failed read - a badge simply stays quiet rather than
  /// guess a number.
  Future<int> getUnattendedOrderCount(String storeId) async {
    final r = await _guard(() async => (await _client
            .get('/stores/$storeId/orders/summary') as Map?)?['awaiting_reply']);
    return switch (r) {
      Success(:final data) => (data as num?)?.toInt() ?? 0,
      _ => 0,
    };
  }

  /// The listed independent escrow providers, each with a https address on
  /// its own official domain only (any other entry is left out).
  Future<List<EscrowProviderOption>> getEscrowProviders() async {
    final r = await _guard(() async => await _client.get('/escrow-providers'));
    if (r case Success(:final data)) {
      final raw = (data as Map?)?['providers'];
      if (raw is! List) return const [];
      final out = <EscrowProviderOption>[];
      for (final item in raw) {
        if (item is! Map) continue;
        final id = item['id'];
        final name = item['name'] ?? item['display_name'];
        final url = item['website_url'];
        final domain = item['canonical_domain'];
        if (id is! String || name is! String || url is! String || domain is! String) continue;
        final uri = Uri.tryParse(url);
        if (uri == null || uri.scheme != 'https') continue;
        final host = uri.host.toLowerCase();
        final dom = domain.toLowerCase();
        if (host != dom && host != 'www.$dom') continue;
        out.add(EscrowProviderOption(id: id, name: name, websiteUrl: url, domain: dom));
      }
      return out;
    }
    return const [];
  }

  /// Sends one order for a whole cart into the store's chat thread. The
  /// server replies with the order summary message it posted there.
  Future<Result<StoreOrder>> createStoreOrder({
    required String storeId,
    required List<Map<String, dynamic>> items,
    String fulfilment = 'delivery',
    String? deliveryAddress,
    String? contactPhone,
    String? note,
    String? paymentArrangement,
    String? paymentProviderId,
    required String idempotencyKey,
  }) =>
      _guard(() async => StoreOrder.fromJson(await _client.post(
            '/orders',
            {
              'store_id': storeId,
              'items': items,
              'fulfilment': fulfilment,
              if (_filled(deliveryAddress)) 'delivery_address': deliveryAddress!.trim(),
              if (_filled(contactPhone)) 'contact_phone': contactPhone!.trim(),
              if (_filled(note)) 'note': note!.trim(),
              if (_filled(paymentArrangement)) 'payment_arrangement': paymentArrangement,
              if (paymentArrangement == 'independent_escrow' && _filled(paymentProviderId))
                'payment_provider_id': paymentProviderId!.trim(),
              'surface': 'app',
            },
            headers: {'X-Idempotency-Key': idempotencyKey},
          ) as Map<String, dynamic>));

  /// Cancels: the store must say why; a buyer may.
  Future<Result<StoreOrder>> cancelOrder(String orderId, {String? reason}) =>
      _orderAction(orderId, StoreOrderAction.cancel, {
        if (_filled(reason)) 'reason': reason!.trim(),
      });

  Future<Result<StoreOrder>> startPreparingOrder(String orderId) =>
      _orderAction(orderId, StoreOrderAction.startPreparing);

  /// Ready for collection, with where and when.
  Future<Result<StoreOrder>> markOrderReady(String orderId, {String? note}) =>
      _orderAction(orderId, StoreOrderAction.markReady, {
        if (_filled(note)) 'fulfilment_note': note!.trim(),
      });

  /// On its way, with who is delivering it.
  Future<Result<StoreOrder>> dispatchOrder(String orderId, {String? note}) =>
      _orderAction(orderId, StoreOrderAction.dispatch, {
        if (_filled(note)) 'dispatch_note': note!.trim(),
      });

  /// The store reports the handover; only the buyer completes the order.
  Future<Result<StoreOrder>> markOrderDelivered(String orderId) =>
      _orderAction(orderId, StoreOrderAction.markDelivered);

  /// The buyer confirms the store's offer - the exact [revision] they saw.
  Future<Result<StoreOrder>> confirmOrder(String orderId, int revision) =>
      _orderAction(orderId, StoreOrderAction.confirm, {'revision': revision});

  Future<Result<StoreOrder>> rejectOrderProposal(String orderId,
          {String? note}) =>
      _orderAction(orderId, StoreOrderAction.rejectProposal, {
        if (_filled(note)) 'note': note!.trim(),
      });

  Future<Result<StoreOrder>> confirmOrderReceived(String orderId) =>
      _orderAction(orderId, StoreOrderAction.confirmReceived);

  Future<Result<StoreOrder>> reportOrderProblem(String orderId, String note) =>
      _orderAction(
          orderId, StoreOrderAction.reportProblem, {'note': note.trim()});

  /// Records what the caller says happened with the payment. It is their
  /// report, labelled as theirs; BROKA does not see or verify payments.
  Future<Result<StoreOrder>> reportOrderPayment(String orderId,
          {required String kind, String? reference, String? note}) =>
      _guard(() async => StoreOrder.fromJson(
              await _client.post('/orders/$orderId/payment-reports', {
            'kind': kind,
            if (_filled(reference)) 'reference': reference!.trim(),
            if (_filled(note)) 'note': note!.trim(),
          }) as Map<String, dynamic>));

  /// The owner's stock switches for one product: whether its stock is
  /// counted, how many are on hand, and a pause on new orders for it.
  Future<Result<StoreListingStock>> setListingStock(
    String storeId,
    String listingId, {
    bool? tracked,
    int? quantity,
    bool? temporarilyUnavailable,
  }) =>
      _guard(() async => StoreListingStock.fromJson(await _client.patch(
            '/stores/$storeId/manage/listings/$listingId/stock',
            {
              if (tracked != null) 'stock_tracked': tracked,
              if (quantity != null) 'quantity': quantity,
              if (temporarilyUnavailable != null)
                'temporarily_unavailable': temporarilyUnavailable,
            },
          ) as Map<String, dynamic>));

  /// Takes new order requests again, or pauses them with [note] for buyers
  /// ("Back on Monday"). Orders already sent carry on either way.
  Future<Result<Store>> setAcceptingOrders(String storeId, bool accepting,
          {String? note}) =>
      updateStore(storeId, {
        'accepting_orders': accepting,
        if (!accepting) 'orders_pause_note': (note ?? '').trim(),
      });

  static bool _filled(String? text) => text != null && text.trim().isNotEmpty;

  /// Suggestions for a title, description, caption or store description.
  /// Nothing is saved to the listing.
  Future<Result<CopySuggestions>> copySuggestions(
    String storeId, {
    required String field,
    String? listingId,
    String? text,
    String language = 'en',
    String tone = 'friendly',
  }) =>
      _guard(() async => CopySuggestions.fromJson(await _client.post(
            '/stores/$storeId/marketing/copy',
            {
              'field': field,
              if (listingId != null) 'listing_id': listingId,
              if (text != null) 'text': text,
              'language': language,
              'tone': tone,
            },
          ) as Map<String, dynamic>));

  // ── Zeno, the seller's marketing partner ─────────────────────────────────
  //
  // The answer is built on the server from this store's live listings and
  // recent campaigns; the app sends the question, the chosen platform or
  // products, and the recent turns it is holding in memory. Nothing here is
  // posted, published or paid for. The conversation is this session's only -
  // there is no saved transcript to restore, so the Studio never implies one.

  Future<Result<SidekickReply>> zenoTurn(
    String storeId, {
    required String message,
    String? platform,
    List<String> productIds = const [],
    String? objective,
    String language = 'en',
    List<({String role, String text})> history = const [],
  }) =>
      _guard(() async => SidekickReply.fromJson(await _client.post(
            '/stores/$storeId/marketing/zeno/turn',
            {
              'message': message.trim(),
              if (platform != null) 'platform': platform,
              'product_ids': productIds,
              if (objective != null) 'objective': objective,
              'language': language,
              'history': [
                for (final turn in history)
                  {'role': turn.role, 'text': turn.text},
              ],
            },
          ) as Map<String, dynamic>));

  /// The platform playbook plus a caption starter from a live product.
  Future<Result<PlatformGuide>> getPlatformGuide(
          String storeId, String platform) =>
      _guard(() async => PlatformGuide.fromJson(await _client
              .get('/stores/$storeId/marketing/platforms/$platform/guide')
          as Map<String, dynamic>));

  /// A concept, script or storyboard to film. The server labels it a script;
  /// no video is generated.
  Future<Result<VideoScript>> generateVideoScript(
    String storeId, {
    String platform = 'tiktok',
    String kind = 'script',
    List<String> productIds = const [],
    String language = 'en',
  }) =>
      _guard(() async => VideoScript.fromJson(await _client.post(
            '/stores/$storeId/marketing/video-script',
            {
              'platform': platform,
              'kind': kind,
              'product_ids': productIds,
              'language': language,
            },
          ) as Map<String, dynamic>));

  /// Meta Ads guidance in KES. Deterministic and read-only: it creates no
  /// campaign, and the seller finishes in Meta Ads Manager.
  Future<Result<AdsPlan>> getAdsPlan(
    String storeId, {
    String? productId,
    String objective = 'traffic',
    int? budgetKes,
    String? audience,
    String? location,
  }) =>
      _guard(() async => AdsPlan.fromJson(await _client.post(
            '/stores/$storeId/marketing/ads-plan',
            {
              if (productId != null) 'product_id': productId,
              'objective': objective,
              if (budgetKes != null) 'budget_kes': budgetKes,
              if (audience != null && audience.trim().isNotEmpty)
                'audience': audience.trim(),
              if (location != null && location.trim().isNotEmpty)
                'location': location.trim(),
            },
          ) as Map<String, dynamic>));
}

final storesRepository = StoresRepository();
