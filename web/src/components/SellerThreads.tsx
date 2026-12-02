'use client'

// The store's conversations with customers, for its owner: customers
// waiting for a reply first (marked, and counted on the "My store" tab),
// then the rest, newest first - each with who, what about, the newest line,
// when, and how many of the customer's messages are unread. The API builds
// the list from the conversation itself (GET /stores/{id}/conversations):
// the customer's and the store's own words, never Zeno's notes or a media
// address. Read again every 30 seconds while the page is on screen, and when
// the owner comes back to the tab.
import Link from 'next/link'
import { useEffect, useState } from 'react'

import { listTime } from '@/lib/messages'
import { sellerMessagesPath } from '@/lib/orders'
import { type StoreThread, type StoreThreads, threadKey } from '@/lib/seller'
import { refreshSession } from '@/lib/session-client'
import { webFetch } from '@/lib/web-api'

import { EmptyState } from './EmptyState'
import styles from './notifications.module.css'

const POLL_MS = 30_000

export function useStoreThreads(storeId: string | null, version = 0) {
  const [threads, setThreads] = useState<StoreThreads | null>(null)
  const [error, setError] = useState<string | null>(null)
  useEffect(() => {
    if (!storeId) return
    let live = true
    const read = async () => {
      const r = await webFetch<StoreThreads>(`/api/stores/seller/conversations?store=${encodeURIComponent(storeId)}`)
      if (!live) return
      if (r.ok) {
        setThreads(r.data)
        setError(null)
      } else if (r.status === 401) void refreshSession()
      else setError(r.error.message)
    }
    void read()
    const t = setInterval(() => {
      if (document.visibilityState === 'visible') void read()
    }, POLL_MS)
    const onVisible = () => {
      if (document.visibilityState === 'visible') void read()
    }
    document.addEventListener('visibilitychange', onVisible)
    return () => {
      live = false
      clearInterval(t)
      document.removeEventListener('visibilitychange', onVisible)
    }
  }, [storeId, version])
  return { threads, error }
}

function preview(t: StoreThread): string {
  const text = t.last.text || 'Open the conversation'
  return t.last.role === 'seller' ? `You: ${text}` : text
}

export function SellerThreadList({
  threads,
  error,
  activeKey,
  limit,
}: {
  threads: StoreThreads | null
  error: string | null
  activeKey?: string | null
  /** Only the first few (the store's front page). */
  limit?: number
}) {
  if (!threads) {
    if (error) {
      return (
        <p className={styles.optInError} role="alert">
          {error}
        </p>
      )
    }
    return (
      <div aria-busy="true" className={styles.threadList}>
        <span className="visually-hidden">Loading your conversations…</span>
        {[0, 1, 2].map((i) => (
          <span key={i} className={`skeleton ${styles.threadPlaceholder}`} />
        ))}
      </div>
    )
  }
  const rows = limit ? threads.items.slice(0, limit) : threads.items
  if (rows.length === 0) {
    return (
      <EmptyState icon="chat" title="No conversations yet" testId="no-store-conversations">
        <p>When a customer writes to your store - about a product or anything else - the conversation shows here.</p>
      </EmptyState>
    )
  }
  return (
    <ul className={styles.threadList} aria-label="Conversations with customers" data-testid="store-threads">
      {rows.map((t) => {
        const key = threadKey(t)
        const when = listTime(t.last.at)
        return (
          <li key={key}>
            <Link
              href={sellerMessagesPath({ storeId: t.store_id, buyerId: t.buyer_id, listingId: t.listing_id })}
              prefetch={false}
              className={`${styles.threadRow} ${t.awaiting_reply ? styles.threadWaiting : ''}`}
              aria-current={key === activeKey ? 'true' : undefined}
              data-testid="store-thread"
            >
              <span>
                <span className={styles.threadName}>{t.buyer_name}</span>{' '}
                <span className={styles.threadAbout}>
                  {t.listing_name ? `· About ${t.listing_name}` : '· Store conversation'}
                </span>
                <span className={styles.threadPreview}>{preview(t)}</span>
              </span>
              <span className={styles.threadMeta}>
                {when && <time dateTime={t.last.at ?? undefined}>{when}</time>}
                {t.unread > 0 && (
                  <span className={styles.badge} aria-label={`${t.unread} unread`}>
                    {t.unread > 99 ? '99+' : t.unread}
                  </span>
                )}
                {t.awaiting_reply && <span className={styles.waitingTag}>Waiting for your reply</span>}
              </span>
            </Link>
          </li>
        )
      })}
    </ul>
  )
}
