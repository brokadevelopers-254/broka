// The store home's category hero carousel, matched to the web storefront
// (web/src/lib/category-art.ts HERO_ART and web/src/lib/store-hero.ts). One
// slide per top-level category the store sells, using the same banner files
// the web shop serves, bundled under assets/category_heroes/.
import 'package:flutter/foundation.dart';

/// One slide of the store home carousel: a category's banner and its name.
@immutable
class StoreHeroSlide {
  const StoreHeroSlide({required this.assetPath, required this.label});

  final String assetPath;
  final String label;

  @override
  bool operator ==(Object other) =>
      other is StoreHeroSlide &&
      other.assetPath == assetPath &&
      other.label == label;

  @override
  int get hashCode => Object.hash(assetPath, label);
}

class StoreHeroBanners {
  const StoreHeroBanners._();

  static const String fallbackAsset = 'assets/category_heroes/other.webp';
  static const int maxSlides = 6;

  /// The same category-to-file table as the web storefront's HERO_ART, plus
  /// the old "Vehicles" name for Automobiles that old stores still carry.
  static const Map<String, String> _files = {
    'automobiles': 'automobiles.webp',
    'vehicles': 'automobiles.webp',
    'property': 'property.webp',
    'land': 'land.webp',
    'electronics': 'electronics.webp',
    'fashion': 'fashion.webp',
    'agriculture': 'agriculture.webp',
    'home & furniture': 'home-and-furniture.webp',
    'food and food stuffs': 'food-and-beverages.webp',
    'construction': 'construction.webp',
    'beauty & personal care': 'beauty-and-personal-care.webp',
    'health & medical': 'health-and-medical.webp',
    'baby & kids': 'baby-and-kids.webp',
    'gaming': 'gaming.webp',
    'sports & fitness': 'sports-and-fitness.webp',
    'books & education': 'books-and-education.webp',
    'music & instruments': 'music-and-instruments.webp',
    'arts & crafts': 'arts-and-crafts.webp',
    'business & industrial': 'business-and-industrial.webp',
    'pets & animals': 'pets-and-animals.webp',
    'services': 'services.webp',
    'other': 'other.webp',
  };

  /// The banner for [category], or null when no banner belongs to it. An
  /// unknown category is skipped rather than shown under the "Other" picture
  /// - the same rule as the web shop's buildStoreHeroSlides.
  static String? assetPathFor(String? category) {
    final key = category?.trim().toLowerCase();
    if (key == null || key.isEmpty) return null;
    final file = _files[key];
    return file == null ? null : 'assets/category_heroes/$file';
  }

  /// Up to [maxSlides] distinct banners for the categories the store sells:
  /// its primary category, every selling category, then the categories its
  /// live catalogue actually has (the listing categories read from the
  /// server). Each banner appears once, and a shop with no matching category
  /// gets the neutral "Other" banner so the carousel is never blank.
  static List<StoreHeroSlide> slides({
    String? primary,
    Iterable<String> selling = const [],
    Iterable<String> listing = const [],
    String? fallbackLabel,
  }) {
    final seen = <String>{};
    final slides = <StoreHeroSlide>[];

    void push(String? raw) {
      final label = raw?.trim() ?? '';
      if (label.isEmpty || slides.length >= maxSlides) return;
      final asset = assetPathFor(label);
      if (asset == null || !seen.add(asset)) return;
      slides.add(StoreHeroSlide(assetPath: asset, label: label));
    }

    push(primary);
    selling.forEach(push);
    listing.forEach(push);

    if (slides.isEmpty) {
      final label = (primary?.trim().isNotEmpty ?? false)
          ? primary!.trim()
          : (fallbackLabel?.trim().isNotEmpty ?? false)
              ? fallbackLabel!.trim()
              : 'Other';
      slides.add(StoreHeroSlide(assetPath: fallbackAsset, label: label));
    }
    return slides;
  }
}
