import type { HeroSlide } from '@/components/HeroCarousel'
import type { ProductCardData } from '@/lib/catalogue'
import { categoryHeroPath } from '@/lib/category-art'
import type { StoreView } from '@/lib/storefront'
import type { StoreCategory } from '@/lib/types'

const MAX_HERO_SLIDES = 6

/**
 * Builds up to 6 distinct auto-scrolling hero slides for a store:
 * 1. The store's own uploaded cover and shop photo(s).
 * 2. Distinct top-level category hero banners for categories the store sells.
 * 3. Distinct real product photos so single-category stores still scroll.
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
  const heroImage = view.cover?.src ?? view.photos[0]?.src ?? null
  const heroSrcSet = view.cover?.src && heroImage === view.cover.src ? view.cover.srcSet ?? undefined : undefined
  const seen = new Set<string>()
  const slides: HeroSlide[] = []

  const push = (slide: HeroSlide) => {
    if (slides.length >= MAX_HERO_SLIDES || !slide.src || seen.has(slide.src)) return
    seen.add(slide.src)
    slides.push(slide)
  }

  // 1. Store's uploaded cover / photo(s) first.
  if (heroImage) {
    push({ src: heroImage, srcSet: heroSrcSet, label: store.name })
  }
  for (const photo of view.photos) {
    push({ src: photo.src, label: store.name })
  }

  // 2. Distinct top-level category hero banners the store actually sells.
  const pushCategoryHero = (name: string | null | undefined, label: string) => {
    const trimmed = name?.trim()
    if (!trimmed) return
    const candidate = categoryHeroPath(trimmed)
    if (candidate.endsWith('/other.webp') && trimmed.toLowerCase() !== 'other') return
    push({ src: candidate, label })
  }

  if (!heroImage) {
    push({ src: categoryHeroPath(store.category), label: store.category || store.name })
  } else {
    pushCategoryHero(store.category, store.category || store.name)
  }
  for (const cat of view.sellCategories) {
    pushCategoryHero(cat, cat)
  }
  for (const tile of tileNames) {
    pushCategoryHero(tile.category ?? tile.name, tile.name)
  }
  for (const cat of categories) {
    pushCategoryHero(cat.name, cat.name)
  }

  // 3. Distinct real product photos so single-category stores still scroll.
  for (const product of products) {
    if (product.image) {
      push({
        src: product.image,
        srcSet: product.imageSrcSet ?? undefined,
        label: product.name,
      })
    }
  }

  return slides
}
