import type { HeroSlide } from '@/components/HeroCarousel'
import type { ProductCardData } from '@/lib/catalogue'
import { categoryHeroPath } from '@/lib/category-art'
import type { StoreView } from '@/lib/storefront'
import type { StoreCategory } from '@/lib/types'

const MAX_HERO_SLIDES = 6

/**
 * Builds up to 6 distinct auto-scrolling carousel slides for a store:
 * 1. Distinct top-level category hero banners for categories the store sells.
 * 2. Distinct real product photos so single-category stores still scroll.
 *
 * The store's own uploaded cover/shop photo is intentionally omitted here —
 * it belongs in the store details (/about) page rather than the category strip.
 */
export function buildStoreHeroSlides({
  view,
  categories = [],
  products = [],
  tileNames = [],
}: {
  view: StoreView
  categories?: StoreCategory[]
  products?: ProductCardData[]
  tileNames?: Array<{ category?: string | null; name: string }>
}): HeroSlide[] {
  const { store } = view
  const seen = new Set<string>()
  const slides: HeroSlide[] = []

  const push = (slide: HeroSlide) => {
    if (slides.length >= MAX_HERO_SLIDES || !slide.src || seen.has(slide.src)) return
    seen.add(slide.src)
    slides.push(slide)
  }

  // 1. Distinct top-level category hero banners the store actually sells.
  const pushCategoryHero = (name: string | null | undefined, label: string) => {
    const trimmed = name?.trim()
    if (!trimmed) return
    const candidate = categoryHeroPath(trimmed)
    if (candidate.endsWith('/other.webp') && trimmed.toLowerCase() !== 'other') return
    push({ src: candidate, label })
  }

  pushCategoryHero(store.category, store.category || store.name)
  for (const cat of view.sellCategories) {
    pushCategoryHero(cat, cat)
  }
  for (const tile of tileNames) {
    pushCategoryHero(tile.category ?? tile.name, tile.name)
  }
  for (const cat of categories) {
    pushCategoryHero(cat.name, cat.name)
  }

  // 2. Only fall back to real product photos for single-category stores so
  // multi-category stores never mix raw product photos into category banners.
  if (slides.length < 2) {
    for (const product of products) {
      if (product.image) {
        push({
          src: product.image,
          srcSet: product.imageSrcSet ?? undefined,
          label: product.name,
        })
      }
    }
  }

  // 3. Last-resort fallback when a store has no matching category hero or product photo.
  if (slides.length === 0) {
    push({ src: categoryHeroPath(store.category), label: store.category || store.name })
  }

  return slides
}
