'use client'

import Link from 'next/link'
import { useEffect, useState } from 'react'

import { Icon } from './Icon'
import styles from './store-entry-choice.module.css'

const KEY_PREFIX = 'broka-store-entry:'

function readSeen(slug: string): boolean {
  try {
    return window.sessionStorage.getItem(`${KEY_PREFIX}${slug}`) === '1'
  } catch {
    return false
  }
}

function writeSeen(slug: string): void {
  try {
    window.sessionStorage.setItem(`${KEY_PREFIX}${slug}`, '1')
  } catch {
    // Ignore storage errors (private mode / blocked storage).
  }
}

function cameFromInsideStore(slug: string): boolean {
  if (typeof document === 'undefined' || !document.referrer) return false
  try {
    const ref = new URL(document.referrer)
    if (ref.origin !== window.location.origin) return false
    const prefix = `/store/${slug}/`
    return ref.pathname.startsWith(prefix) || ref.pathname === `/store/${slug}`
  } catch {
    return false
  }
}

export interface StoreEntryChoiceProps {
  storeSlug: string
  storeName: string
  detailsPath: string
  logo: string | null
  initial: string
  place: string | null
  isVirtual: boolean
  category: string | null
  verified: boolean
  rating: number | null
  listingCount: number | null
}

export function StoreEntryChoice({
  storeSlug,
  storeName,
  detailsPath,
  logo,
  initial,
  place,
  isVirtual,
  category,
  verified,
  rating,
  listingCount,
}: StoreEntryChoiceProps) {
  const [open, setOpen] = useState(false)

  useEffect(() => {
    if (readSeen(storeSlug)) return
    if (cameFromInsideStore(storeSlug)) {
      writeSeen(storeSlug)
      return
    }
    const id = window.requestAnimationFrame(() => setOpen(true))
    return () => window.cancelAnimationFrame(id)
  }, [storeSlug])

  useEffect(() => {
    if (!open) return
    const prevOverflow = document.body.style.overflow
    document.body.style.overflow = 'hidden'
    const onKeyDown = (event: KeyboardEvent) => {
      if (event.key === 'Escape') {
        writeSeen(storeSlug)
        setOpen(false)
      }
    }
    window.addEventListener('keydown', onKeyDown)
    return () => {
      document.body.style.overflow = prevOverflow
      window.removeEventListener('keydown', onKeyDown)
    }
  }, [open, storeSlug])

  const dismiss = () => {
    writeSeen(storeSlug)
    setOpen(false)
  }

  if (!open) return null

  const metaParts: string[] = []
  if (category) metaParts.push(category)
  if (place) metaParts.push(place)
  else if (isVirtual) metaParts.push('Online store')

  const scoreText = typeof rating === 'number' && !Number.isNaN(rating) ? `${rating.toFixed(1)}/10` : null
  const productsText =
    typeof listingCount === 'number' && listingCount > 0
      ? `${listingCount} ${listingCount === 1 ? 'product' : 'products'}`
      : null

  return (
    <div
      className={styles.backdrop}
      role="presentation"
      onClick={(event) => {
        if (event.target === event.currentTarget) dismiss()
      }}
    >
      <div className={styles.sheet} role="dialog" aria-modal="true" aria-labelledby="store-entry-title">
        <span className={styles.eyebrow}>Welcome</span>

        <div className={styles.identity}>
          <div className={styles.logoWrap}>
            {logo ? (
              // eslint-disable-next-line @next/next/no-img-element
              <img src={logo} alt={`${storeName} logo`} className={styles.logo} />
            ) : (
              <span className={styles.initial} aria-hidden="true">
                {initial}
              </span>
            )}
          </div>
          <div className={styles.identityText}>
            <h2 id="store-entry-title" className={styles.title}>
              {storeName}
              {verified && (
                <span className={styles.verified} title="Verified seller" aria-label="Verified seller">
                  <Icon name="verified" size={16} />
                </span>
              )}
            </h2>
            {metaParts.length > 0 && <p className={styles.meta}>{metaParts.join(' · ')}</p>}
            {(scoreText || productsText) && (
              <p className={styles.stats}>
                {scoreText && <span>Store score {scoreText}</span>}
                {scoreText && productsText && <span aria-hidden="true">·</span>}
                {productsText && <span>{productsText}</span>}
              </p>
            )}
          </div>
        </div>

        <p className={styles.prompt}>Where would you like to start?</p>

        <div className={styles.actions}>
          <Link href={detailsPath} className={styles.primaryAction} onClick={() => writeSeen(storeSlug)}>
            <span className={styles.actionIcon} aria-hidden="true">
              <Icon name="info" size={20} />
            </span>
            <span className={styles.actionCopy}>
              <span className={styles.actionTitle}>View store details</span>
              <span className={styles.actionHint}>Owner, location, hours &amp; reviews</span>
            </span>
            <Icon name="chevron" size={16} />
          </Link>

          <button type="button" className={styles.secondaryAction} onClick={dismiss}>
            <span className={styles.actionIcon} aria-hidden="true">
              <Icon name="home" size={20} />
            </span>
            <span className={styles.actionCopy}>
              <span className={styles.actionTitle}>Go to store home</span>
              <span className={styles.actionHint}>Browse products &amp; categories</span>
            </span>
            <Icon name="chevron" size={16} />
          </button>
        </div>
      </div>
    </div>
  )
}
