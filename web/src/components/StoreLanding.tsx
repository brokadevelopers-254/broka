// A store's home: an inventory-aware shopfront, not a dashboard of widgets.
// The hero identifies the seller, shows the store's own cover (or its
// category's art when it uploaded none) and offers the next useful action.
// Its readout contains only measured facts. Departments come next, then the
// products themselves, then what buying here means; when the catalogue is
// empty, a designed invitation to ask what is available takes the place of
// the product grid. Nothing here invents inventory, discounts or metrics.
//
// The page is category-adaptive rather than 16 templates: one system reads
// the store's own category, colours it with that category's palette
// (lib/categories.ts, the same pair the app uses) and draws every
// illustration from the real department art (lib/category-art.ts). A food
// shop and a phone shop therefore open on different light, and neither ever
// shows a department the store does not sell.
import Link from 'next/link'
import type { CSSProperties } from 'react'

import { storeCategoryTiles } from '@/components/CategoryPills'
import { type ProductCardData, filtersQuery } from '@/lib/catalogue'
import { categoryArtPath, categoryHeroPath } from '@/lib/category-art'
import { plural } from '@/lib/format'
import { asset, storeDetailsPath, storeMessagesPath, storeShopPath } from '@/lib/links'
import { buyerStars, replyTimeLabel, reviewCountLabel, reviewDate } from '@/lib/ratings'
import { ESCROW_EXPLAINER } from '@/lib/safety'
import type { StoreCategory, StoreReviews } from '@/lib/types'
import type { StoreView } from '@/lib/storefront'

import { AddToCart } from './AddToCart'
import { AppButton } from './AppButton'
import { EscrowExplainerVideo } from './EscrowExplainerVideo'
import { HeroCarousel, type HeroSlide } from './HeroCarousel'
import { Icon } from './Icon'
import { Perks } from './Perks'
import { Price } from './Price'
import { ProductCard } from './ProductCard'
import { Stars } from './Stars'
import styles from './store-landing.module.css'
import { ZenoGuide } from './ZenoGuide'

// BROKA's own empty-catalogue artwork (generated for this page, 11 KB): a
// lit bag on a dark plinth, tinted by the store's category in CSS. It is
// illustration only - it never stands in for a product photograph.
const EMPTY_ART = asset('/landing/empty-catalogue.webp')

const HEX = /^#[0-9a-f]{6}$/i

/** A category colour at an alpha (two hex digits), or the colour alone. */
const tint = (hex: string | undefined, alpha: string) => (hex && HEX.test(hex) ? `${hex}${alpha}` : undefined)

/** The store's measured reply time, as a figure and its unit: "25" "min". */
function replyFigure(minutes: number | null | undefined): { value: string; unit: string } | null {
  if (minutes == null || Number.isNaN(minutes) || minutes < 0) return null
  if (minutes < 1) return { value: '<1', unit: 'min' }
  if (minutes < 60) return { value: String(Math.round(minutes)), unit: 'min' }
  if (minutes < 1440) return { value: (minutes / 60).toFixed(1).replace(/\.0$/, ''), unit: 'h' }
  return { value: (minutes / 1440).toFixed(1).replace(/\.0$/, ''), unit: 'days' }
}

/** Two digits, as the sections number themselves: 01, 02... */
const index = (n: number) => String(n).padStart(2, '0')

export function StoreLanding({
  view,
  categories,
  products,
  storeId,
  reviews = null,
}: {
  view: StoreView
  categories: StoreCategory[]
  products: ProductCardData[]
  storeId: string
  /** The store's buyer reviews, for "What buyers say"; null hides it. */
  reviews?: StoreReviews | null
}) {
  const { store } = view
  const owner = store.owner
  const shopPath = storeShopPath(store.slug)
  const [spotlight, ...moreProducts] = products
  const mappedTiles = storeCategoryTiles(categories, store.category)
  const tiles = mappedTiles.length ? mappedTiles : view.sellCategories.map((name) => ({
    name,
    parent: name,
    count: 0,
    category: name,
    subcategoryId: null,
    art: categoryArtPath(name),
  }))
  // The shelves a buyer can see at a glance. A long list scrolls on a phone
  // and wraps into even columns on a wide screen; "See all" is the way into
  // the rest of the catalogue.
  const shownTiles = tiles.slice(0, 8)
  const shownProducts = moreProducts.slice(0, 8)
  const hasNoProducts = products.length === 0
  const emptyStore = store.is_active && hasNoProducts
  const heroImage = view.cover?.src ?? view.photos[0]?.src ?? null
  const heroSrcSet = view.cover?.src && heroImage === view.cover.src ? view.cover.srcSet ?? undefined : undefined
  const context = [store.category, view.isVirtual ? view.delivery : view.place].filter(Boolean).join(' · ')
  const description = view.description || (spotlight
    ? `Explore the collection from ${store.name} and see what is available today.`
    : `Browse ${store.name}'s departments and check back as new products are added.`)
  const deals = owner?.completed_deals ?? 0
  // When it opens, for a shop with premises and hours: only what the
  // store's record says, never a guess. (An online store's delivery area is
  // already on the line under its name.)
  const status = !view.isVirtual && view.hours.length > 0 ? view.openLabel : null
  const reply = replyFigure(store.response_minutes)
  // The same reply time as a sentence, in the store details page's words.
  const replyLine = replyTimeLabel(store.response_minutes)
  const heroArt = categoryHeroPath(store.category)
  const fallbackArt = categoryArtPath(store.category)
  const heroSlides: HeroSlide[] = (() => {
    const MAX_SLIDES = 6
    const seen = new Set<string>()
    const slides: HeroSlide[] = []
    const push = (slide: HeroSlide) => {
      if (slides.length >= MAX_SLIDES || !slide.src || seen.has(slide.src)) return
      seen.add(slide.src)
      slides.push(slide)
    }

    // 1. Store's uploaded cover/photo(s) first.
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
      push({ src: heroArt, label: store.category || store.name })
    } else {
      pushCategoryHero(store.category, store.category || store.name)
    }
    for (const cat of view.sellCategories) {
      pushCategoryHero(cat, cat)
    }
    for (const tile of tiles) {
      pushCategoryHero(tile.category ?? tile.name, tile.name)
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
  })()
  // With store orders on, a question needs no app: the conversation is on
  // the website, so it is the hero's second action. Without them it opens
  // the app, and stays with the store's story further down.
  const webMessages = store.is_active && Boolean(owner) && store.orders_enabled === true
  const appMessages = store.is_active && Boolean(owner) && store.orders_enabled !== true
  const departmentsHref = tiles.length > 0 ? '#collections-title' : shopPath
  const primaryHref = products.length > 0
    ? shopPath
    : webMessages
      ? departmentsHref
      : shopPath
  const primaryLabel = products.length > 0
    ? 'Browse products'
    : webMessages
      ? 'Browse departments'
      : 'Visit the shop'
  // Buyer reviews worth quoting: the ones with words in them, newest first
  // as the API sends them.
  const quoted = (reviews?.reviews ?? [])
    .flatMap((review) => {
      const text = review.comment?.trim()
      return text ? [{ ...review, text }] : []
    })
    .slice(0, 3)
  const reviewSummary = reviews?.summary && reviews.summary.count > 0 ? reviews.summary : null
  // The record, as figures: each only when the API sends it. The store
  // score is out of 10 and says so; the buyer average (out of 5) is with
  // the reviews below, never beside it.
  const readout: Array<{ key: string; value: string; unit?: string; label: string; gauge?: number }> = []
  if (store.rating != null) {
    readout.push({ key: 'score', value: store.rating.toFixed(1), unit: '/10', label: 'Store score', gauge: Math.min(Math.max(store.rating / 10, 0), 1) })
  }
  if (deals > 0) readout.push({ key: 'deals', value: String(deals), label: deals === 1 ? 'Deal done' : 'Deals done' })
  if (store.listing_count > 0) {
    readout.push({ key: 'products', value: String(store.listing_count), label: store.listing_count === 1 ? 'Product' : 'Products' })
  }
  if (reply) readout.push({ key: 'reply', value: reply.value, unit: reply.unit, label: 'Usual reply' })
  const spotlightBuyable = Boolean(spotlight && !spotlight.isAuction && (spotlight.availability ?? 'available') === 'available')
  const [tintA, tintB] = view.gradient
  const lit = {
    '--tint-a': tintA,
    '--tint-a-soft': tint(tintA, '3d'),
    '--tint-b-soft': tint(tintB ?? tintA, '33'),
  } as CSSProperties
  let section = 0

  return (
    <div className={styles.landing} style={lit}>
      <main id="main-content" className={styles.main}>
        <section className={styles.hero} data-empty={emptyStore || undefined} aria-labelledby="landing-title">
          <div className={styles.heroCard} data-category-hero={!heroImage || undefined}>
            {!heroImage && (
              // eslint-disable-next-line @next/next/no-img-element
              <img src={heroArt} alt="" className={styles.heroBackdrop} aria-hidden="true" fetchPriority="high" />
            )}
            <span className={styles.heroGlow} aria-hidden="true" />

            <div className={styles.heroCopy}>
              <p className={styles.welcome}>
                <span className={styles.welcomeStar} aria-hidden="true">
                  <Icon name="store" size={13} />
                </span>
                Welcome to {store.name}
              </p>
              <h1 id="landing-title" className={styles.title} data-long={store.name.length > 16 || undefined}>
                {store.name}
              </h1>
              {context && (
                <p className={styles.context}>
                  <Icon name={view.isVirtual ? 'truck' : 'pin'} size={15} />
                  <span>{context}</span>
                </p>
              )}
              <p className={styles.description}>{description}</p>
              <div className={styles.actions}>
                {store.is_active && (
                  <Link href={primaryHref} className={styles.primaryAction}>
                    {primaryLabel} <Icon name="arrow" size={18} />
                  </Link>
                )}
                {emptyStore && webMessages ? (
                  <Link href={storeMessagesPath(store.slug)} className={styles.secondaryAction}>
                    <Icon name="chat" size={18} /> Message this store
                  </Link>
                ) : webMessages ? (
                  <Link href={storeMessagesPath(store.slug)} className={styles.secondaryAction} data-testid="message-store">
                    <Icon name="chat" size={18} /> Message this store
                  </Link>
                ) : (
                  <Link href={storeDetailsPath(store.slug)} className={styles.secondaryAction}>
                    <Icon name="info" size={18} /> Store details
                  </Link>
                )}
              </div>
              <ul className={styles.proof} aria-label="This store's record">
                {owner?.verified && (
                  <li className={styles.proofVerified}>
                    <Icon name="verified" size={15} /> Verified seller
                  </li>
                )}
                {store.is_active && owner?.online && (
                  <li className={styles.proofOpen}>
                    <span className={styles.liveDot} aria-hidden="true" /> Seller online now
                  </li>
                )}
                {status && store.is_active && (
                  <li className={view.openNow ? styles.proofOpen : undefined}>
                    {view.openNow ? <span className={styles.liveDot} aria-hidden="true" /> : <Icon name="clock" size={14} />}
                    {status}
                  </li>
                )}
                {view.delivery && (
                  <li>
                    <Icon name="truck" size={14} /> {view.delivery}
                  </li>
                )}
                {store.rating == null && !owner?.verified && deals === 0 && store.is_active && !view.delivery && (
                  <li>
                    <Icon name="store" size={14} /> Shop directly with the store
                  </li>
                )}
              </ul>
              {emptyStore && (
                <p className={styles.inventoryNote} role="status">
                  <span className={styles.inventoryDot} aria-hidden="true" />
                  <span><strong>Catalogue is empty for now</strong><small>Message the store to ask what is available.</small></span>
                </p>
              )}
              {!store.is_active && <p className={styles.paused} role="status">This store is taking a break right now.</p>}
            </div>

            <div className={styles.stage}>
              <Link
                href={shopPath}
                className={styles.heroVisual}
                aria-label={`Browse ${store.name} products`}
              >
                <HeroCarousel
                  slides={heroSlides}
                  className={!heroImage ? styles.visualFallback : undefined}
                />
                {!heroImage && !heroArt && fallbackArt && (
                  // eslint-disable-next-line @next/next/no-img-element
                  <img src={fallbackArt} alt="" className={styles.visualFallbackArt} />
                )}
                <span className={styles.visualShade} />
                <span className={styles.visualScan} aria-hidden="true" />
                <span className={styles.visualTag}>
                  <span className={styles.eyebrowDot} aria-hidden="true" />
                  {context || 'On BROKA'}
                </span>
                {heroImage && (
                  <span className={styles.visualCaption}>
                    <span className={styles.visualCaptionText}>
                      <strong>{emptyStore ? 'Store photo' : store.listing_count > 0 ? plural(store.listing_count, 'product') : 'Collections'}</strong>
                      <span>{emptyStore ? 'not a product listing' : store.listing_count > 0 ? 'to explore' : 'to discover'}</span>
                    </span>
                    <span className={styles.visualArrow} aria-hidden="true">
                      <Icon name="arrow" size={16} />
                    </span>
                  </span>
                )}
              </Link>
              {spotlight && (
                <div className={styles.spotlight} data-spot>
                  <Link href={spotlight.href} className={styles.spotlightLink}>
                    <span className={styles.spotlightImage}>
                      {spotlight.image ? (
                        // eslint-disable-next-line @next/next/no-img-element
                        <img src={spotlight.image} srcSet={spotlight.imageSrcSet ?? undefined} sizes="96px" alt="" />
                      ) : (
                        <span aria-hidden="true">{spotlight.emoji}</span>
                      )}
                    </span>
                    <span className={styles.spotlightText}>
                      <small>{spotlight.isAuction ? 'Auction' : 'Just in'}</small>
                      <strong>{spotlight.name}</strong>
                      <Price label={spotlight.priceLabel} className={styles.spotlightPrice} />
                    </span>
                    <span className={styles.spotlightGo} aria-hidden="true">
                      <Icon name="chevron" size={18} />
                    </span>
                  </Link>
                  {spotlightBuyable && (
                    <div className={styles.spotlightBuy}>
                      <AddToCart storeId={storeId} product={spotlight} />
                    </div>
                  )}
                </div>
              )}
            </div>

            {readout.length > 0 && (
              <dl className={styles.readout} data-count={readout.length}>
                {readout.map((r) => (
                  <div key={r.key} className={styles.reading}>
                    <dt>{r.label}</dt>
                    <dd>
                      {r.gauge != null && (
                        // The score's dial: decoration beside the figure,
                        // which says it in words.
                        <svg className={styles.gauge} viewBox="0 0 44 44" aria-hidden="true" focusable="false">
                          <circle cx="22" cy="22" r="18" pathLength={100} className={styles.gaugeTrack} />
                          <circle
                            cx="22"
                            cy="22"
                            r="18"
                            pathLength={100}
                            className={styles.gaugeFill}
                            style={{ strokeDasharray: `${Math.round(r.gauge * 100)} 100` }}
                          />
                        </svg>
                      )}
                      <span className={styles.readingValue}>{r.value}</span>
                      {r.unit && <span className={styles.readingUnit}>{r.unit}</span>}
                    </dd>
                  </div>
                ))}
              </dl>
            )}
          </div>
        </section>

        {shownTiles.length > 0 && (
          <section className={`${styles.section} reveal`} aria-labelledby="collections-title">
            <div className={styles.sectionHead}>
              <div>
                <p className={styles.sectionEyebrow}>
                  <span className={styles.sectionIndex} aria-hidden="true">{index(++section)}</span>
                  {emptyStore ? 'Start with a department' : 'Explore the store'}
                </p>
                <h2 id="collections-title">Shop by department</h2>
              </div>
              <Link href={shopPath} className={styles.textLink}>
                See all <Icon name="arrow" size={15} />
              </Link>
            </div>
            <nav className={styles.departments} aria-label="Store departments" data-count={shownTiles.length}>
              {shownTiles.map((tile) => {
                const href = `${shopPath}${filtersQuery({ category: tile.category, subcategoryId: tile.subcategoryId })}`
                return (
                  <Link
                    key={tile.subcategoryId ?? tile.name}
                    href={href}
                    className={styles.department}
                    aria-label={`${tile.name}, ${tile.count} ${tile.count === 1 ? 'product' : 'products'}`}
                  >
                    <span className={styles.departmentArt}>
                      {tile.art ? (
                        // eslint-disable-next-line @next/next/no-img-element
                        <img src={tile.art} alt="" loading="lazy" decoding="async" />
                      ) : (
                        <span className={styles.departmentMonogram} aria-hidden="true">{tile.parent.slice(0, 1)}</span>
                      )}
                    </span>
                    <span className={styles.departmentName}>{tile.name}</span>
                    <span className={styles.departmentCount}>
                      {tile.count > 0
                        ? `${tile.count} ${tile.count === 1 ? 'item' : 'items'}`
                        : emptyStore ? 'No products yet' : 'Browse'}
                    </span>
                  </Link>
                )
              })}
              <Link href={shopPath} className={`${styles.department} ${styles.departmentAll}`}>
                <span className={styles.departmentArt}>
                  <span className={styles.departmentAllMark} aria-hidden="true">
                    <Icon name="arrow" size={22} />
                  </span>
                </span>
                <span className={styles.departmentName}>All products</span>
                <span className={styles.departmentCount}>Full catalogue</span>
              </Link>
            </nav>
          </section>
        )}

        {emptyStore && (
          <section className={`${styles.emptyCard} reveal`} aria-labelledby="inventory-title">
            <span className={styles.emptyArt} aria-hidden="true">
              {/* eslint-disable-next-line @next/next/no-img-element */}
              <img src={EMPTY_ART} alt="" loading="lazy" decoding="async" width={1200} height={648} />
            </span>
            <span className={styles.emptyGlow} aria-hidden="true" />
            <div className={styles.emptyBody}>
              <p className={styles.sectionEyebrow}>Catalogue in progress</p>
              <h2 id="inventory-title">Ask about availability.</h2>
              <p>
                {store.name} is still adding products to this catalogue. Send a message to ask what is
                available now, or browse the departments above.
              </p>
              <div className={styles.emptyActions}>
                {webMessages ? (
                  <Link href={storeMessagesPath(store.slug)} className={styles.primaryAction}>
                    <Icon name="chat" size={18} /> Contact seller
                  </Link>
                ) : (
                  <AppButton label="Message this store" storeChat className={styles.primaryAction} />
                )}
              </div>
            </div>
            <span className={styles.emptyMark} aria-hidden="true">{view.initial}</span>
          </section>
        )}

        {shownProducts.length > 0 && (
          <section className={`${styles.section} reveal`} aria-labelledby="products-title">
            <div className={styles.sectionHead}>
              <div>
                <p className={styles.sectionEyebrow}>
                  <span className={styles.sectionIndex} aria-hidden="true">{index(++section)}</span> Featured products
                </p>
                <h2 id="products-title">More to discover</h2>
              </div>
              <Link href={shopPath} className={styles.textLink}>Shop all <Icon name="arrow" size={15} /></Link>
            </div>
            <div className={styles.products} data-count={Math.min(shownProducts.length, 4)}>
              {shownProducts.map((product) => (
                <ProductCard key={product.id} product={product} storeId={storeId} />
              ))}
            </div>
          </section>
        )}

        {store.is_active && (
          <section className={`${styles.confidence} reveal`} aria-labelledby="confidence-title">
            <div className={styles.sectionHead}>
              <div>
                <p className={styles.sectionEyebrow}>
                  <span className={styles.sectionIndex} aria-hidden="true">{index(++section)}</span> How buying works here
                </p>
                <h2 id="confidence-title">Shop with confidence</h2>
              </div>
              <Link href={`${storeDetailsPath(store.slug)}#safety-title`} className={styles.textLink}>
                Escrow services <Icon name="arrow" size={15} />
              </Link>
            </div>
            <div className={styles.perks}>
              <Perks verified={Boolean(owner?.verified)} />
            </div>

            {/* Escrow, before the shopping (2026-12-05): a visitor who has
                never used it can watch how it goes here, not only on the page
                that asks them to pay. The card is the picture and a play
                button - the video is fetched only when it is pressed. */}
            <section className={styles.escrowEntry} aria-labelledby="escrow-explainer-title">
              <div className={styles.escrowCopy}>
                <p className={styles.sectionEyebrow}>Before you pay anyone</p>
                <h2 id="escrow-explainer-title">New to escrow?</h2>
                <p>
                  A {ESCROW_EXPLAINER.length} video from BROKA on how escrow works and how to
                  check the services yourself before you pay.
                </p>
                <ZenoGuide className={styles.escrowGuide} servicesHref={`${storeDetailsPath(store.slug)}#safety-title`} />
              </div>
              <EscrowExplainerVideo note={`A ${ESCROW_EXPLAINER.length} video from BROKA. Watch it before you pay anyone.`} />
            </section>
          </section>
        )}

        {reviewSummary && quoted.length > 0 && (
          <section className={`${styles.section} reveal`} aria-labelledby="buyers-title" data-testid="buyer-quotes">
            <div className={styles.sectionHead}>
              <div>
                <p className={styles.sectionEyebrow}>
                  <span className={styles.sectionIndex} aria-hidden="true">{index(++section)}</span> From buyers on BROKA
                </p>
                <h2 id="buyers-title">What buyers say</h2>
              </div>
              <Link href={`${storeDetailsPath(store.slug)}#reviews`} className={styles.textLink}>
                All reviews <Icon name="arrow" size={15} />
              </Link>
            </div>
            <div className={styles.quotes}>
              {/* The buyer-review average is out of 5 - a different figure
                  from the store's 0-10 score in the hero, and labelled so. */}
              <div className={styles.quoteSummary}>
                <p className={styles.quoteScore}>
                  {(reviewSummary.avg ?? 0).toFixed(1)}
                  <span>/5</span>
                </p>
                <Stars
                  value={buyerStars(reviewSummary.avg ?? 0)}
                  label={`Buyer rating ${(reviewSummary.avg ?? 0).toFixed(1)} out of 5`}
                  size={18}
                />
                <p className={styles.quoteCount}>From {reviewCountLabel(reviewSummary.count)}</p>
              </div>
              {quoted.map((review) => {
                const name = review.reviewer_name?.trim() || 'BROKA buyer'
                const date = reviewDate(review.created_at)
                return (
                  <figure key={review.id} className={styles.quote} data-spot>
                    <Stars value={review.rating} label={`${review.rating} out of 5 stars`} size={14} />
                    <blockquote>{review.text}</blockquote>
                    <figcaption>
                      <span className={styles.quoteAvatar} aria-hidden="true">
                        {(Array.from(name)[0] ?? 'B').toUpperCase()}
                      </span>
                      <span>
                        <strong>{name}</strong>
                        {date && <small>{date}</small>}
                      </span>
                    </figcaption>
                  </figure>
                )
              })}
            </div>
          </section>
        )}

        {(view.description || owner) && (
          <section className={`${styles.about} reveal`} aria-labelledby="about-store-title">
            <span className={styles.aboutMark} aria-hidden="true">
              {view.logo ? (
                // eslint-disable-next-line @next/next/no-img-element
                <img src={view.logo} alt="" loading="lazy" />
              ) : (
                view.initial
              )}
            </span>
            <div className={styles.aboutBody}>
              <p className={styles.sectionEyebrow}>About this store</p>
              <h2 id="about-store-title">About {store.name}</h2>
              {view.description && <p>{view.description}</p>}
              {(view.place || view.delivery || replyLine) && (
                <ul className={styles.aboutFacts}>
                  {!view.isVirtual && view.place && (
                    <li>
                      <Icon name="pin" size={15} /> {view.place}
                    </li>
                  )}
                  {view.delivery && (
                    <li>
                      <Icon name="truck" size={15} /> {view.delivery}
                    </li>
                  )}
                  {replyLine && (
                    <li>
                      <Icon name="chat" size={15} /> {replyLine}
                    </li>
                  )}
                </ul>
              )}
            </div>
            <div className={styles.aboutActions}>
              <Link href={storeDetailsPath(store.slug)} className={styles.textLink}>
                Learn more <Icon name="arrow" size={15} />
              </Link>
              {appMessages && <AppButton storeChat label="Message this store" className={styles.aboutChat} />}
            </div>
          </section>
        )}

        {store.is_active && store.listing_count > 0 && products.length > 0 && (
          <section className={`${styles.closer} reveal`} aria-labelledby="closer-title" data-spot>
            <span className={styles.closerGlow} aria-hidden="true" />
            <p className={styles.sectionEyebrow}>The full catalogue</p>
            <h2 id="closer-title">Everything from {store.name}, in one place.</h2>
            <p>
              {plural(store.listing_count, 'product')}
              {view.sellCategories.length > 0 ? ` across ${view.sellCategories.slice(0, 3).join(', ')}` : ''}. Search, filter
              by price and condition, and order straight from the store.
            </p>
            <Link href={shopPath} className={styles.primaryAction}>
              Browse the catalogue <Icon name="arrow" size={18} />
            </Link>
          </section>
        )}
      </main>
    </div>
  )
}
