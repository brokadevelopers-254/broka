import type { CSSProperties } from 'react'
import Link from 'next/link'

import { filtersQuery } from '@/lib/catalogue'
import { placeLine } from '@/lib/format'
import { storeDetailsPath, storeShopPath } from '@/lib/links'
import { NO_DEPOSIT, PAY_LINE, PERK_SEE_FIRST } from '@/lib/safety'
import { storePaths } from '@/lib/store-nav'
import type { StoreView } from '@/lib/storefront'
import type { StoreCategory } from '@/lib/types'

import { HomeLink } from './HomeLink'
import { Icon } from './Icon'
import styles from './StoreFooter.module.css'

export function StoreFooter({ view, categories = [] }: { view: StoreView; categories?: StoreCategory[] }) {
  const { store } = view
  const shopPath = storeShopPath(store.slug)
  const paths = storePaths(store)
  const where = placeLine(store.subcounty, store.county)

  return (
    // data-store-footer keeps the product buy bar clear of the footer.
    <footer className={styles.footer} data-store-footer>
      <div className={styles.storeIntro}>
        <p className={styles.storeName}>{store.name}</p>
        {store.category && <p className={styles.storeMeta}>{store.category}</p>}
        {where && <p className={styles.storeMeta}><Icon name="pin" size={14} /> {where}</p>}
      </div>

      <nav className={styles.linkGrid} aria-label={`${store.name} footer links`}>
        <div className={styles.linkGroup}>
          <h2>Shop</h2>
          <ul>
            <li><Link href={shopPath}>All products</Link></li>
            {categories.slice(0, 5).map((category) => (
              <li key={category.name}>
                <Link href={`${shopPath}${filtersQuery({ category: category.name })}`}>{category.name}</Link>
              </li>
            ))}
          </ul>
        </div>
        <div className={styles.linkGroup}>
          <h2>Help</h2>
          <ul>
            <li><Link href={storeDetailsPath(store.slug)}>Store details</Link></li>
            {paths.messages && <li><Link href={paths.messages}>Message the store</Link></li>}
            {paths.cart && <li><Link href={paths.cart}>Your cart</Link></li>}
            {paths.orders && <li><Link href={paths.orders}>Your orders</Link></li>}
            <li><HomeLink>About BROKA</HomeLink></li>
            <li><Link href="/download">Get the BROKA app</Link></li>
          </ul>
        </div>
      </nav>

      <section className={styles.paying} aria-labelledby="store-footer-paying">
        <h2 id="store-footer-paying">Paying</h2>
        <p className={styles.paymentBadges}>
          <span className={styles.mpesa}>M-PESA</span>
          <span className={styles.payTag}><Icon name="check" size={14} /> {PERK_SEE_FIRST.title}</span>
        </p>
        <p className={styles.paymentNote}>{PAY_LINE} {NO_DEPOSIT}</p>
      </section>

      <div className={styles.footerBase}>
        <p>© {store.name} · Powered by <HomeLink>BROKA</HomeLink>, Kenya&apos;s AI-powered marketplace</p>
      </div>
      <p
        className={styles.footerMark}
        aria-hidden="true"
        style={{ '--len': Array.from(store.name).length } as CSSProperties}
      >
        {store.name}
      </p>
    </footer>
  )
}
