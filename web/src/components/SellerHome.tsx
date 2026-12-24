'use client'

// The store's front desk on the website, for its owner - no app needed:
// what is waiting (new orders, orders that need the store, customers
// waiting for a reply), the orders by what they wait for, and the newest
// conversations. Every order and conversation opens its own page, where the
// store answers it. The same orders and conversations the BROKA app shows.
//
// It keeps itself current while it is open (the orders every 30 seconds it
// is on screen and on coming back to the tab; the counts every minute):
// a browser notification or a text is for when it is closed.
import Link from 'next/link'
import { useEffect, useState } from 'react'

import { notificationsPath } from '@/lib/notifications'
import { formatMinor, formatWhen, type OrderSummary, sellerMessagesPath, sellerOrderPath } from '@/lib/orders'
import { SELLER_GROUPS, type SellerGroup } from '@/lib/seller'
import { refreshSession, signOut, useSession } from '@/lib/session-client'
import { webFetch } from '@/lib/web-api'

import account from './account.module.css'
import { useNotificationSummary } from './AccountTabs'
import { AppButton } from './AppButton'
import { EmptyState } from './EmptyState'
import { Icon } from './Icon'
import { NotificationOptIn } from './NotificationOptIn'
import styles from './notifications.module.css'
import { OrderStatusBadge } from './OrderStatusBadge'
import orders from './orders.module.css'
import { SellerThreadList, useStoreThreads } from './SellerThreads'
import { SignInPanel } from './SignInPanel'

const POLL_MS = 30_000

type Listed = { group: SellerGroup; items: OrderSummary[]; total: number; counts: Record<string, unknown> }

function count(counts: Record<string, unknown> | undefined, key: string): number | null {
  const v = counts?.[key]
  return typeof v === 'number' ? v : null
}

function SellerOrders({ storeId, group, onGroup }: { storeId: string; group: SellerGroup; onGroup: (g: SellerGroup) => void }) {
  const [result, setResult] = useState<Listed | null>(null)
  const [error, setError] = useState<string | null>(null)
  const [reads, setReads] = useState(0)

  useEffect(() => {
    let live = true
    const read = async () => {
      const q = new URLSearchParams({ store: storeId, group })
      const r = await webFetch<Omit<Listed, 'group'>>(`/api/stores/seller/orders?${q}`)
      if (!live) return
      if (r.ok) {
        setError(null)
        setResult({ group, items: r.data.items ?? [], total: r.data.total ?? 0, counts: r.data.counts ?? {} })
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
  }, [storeId, group, reads])

  // Only the list read for this tab is shown under it.
  const items = result && result.group === group ? result.items : null
  const counts = result?.counts
  const spec = SELLER_GROUPS.find((g) => g.key === group)!

  return (
    <section className={styles.section} aria-labelledby="store-orders-title">
      <h2 id="store-orders-title" className={styles.sectionTitle}>
        Orders
      </h2>
      <div className={orders.tabs} role="tablist" aria-label="Which orders">
        {SELLER_GROUPS.map((g) => {
          const n = count(counts, g.key)
          return (
            <button
              key={g.key}
              type="button"
              role="tab"
              aria-selected={group === g.key}
              className={orders.tab}
              onClick={() => {
                setError(null)
                onGroup(g.key)
              }}
            >
              {g.label}
              {n !== null && g.key !== 'all' && n > 0 ? ` (${n})` : ''}
            </button>
          )
        })}
      </div>
      {error && (
        <p className={orders.error} role="alert">
          {error}{' '}
          <button type="button" className={orders.linkish} onClick={() => setReads((n) => n + 1)}>
            Try again
          </button>
        </p>
      )}
      {!items && !error && (
        <div className={orders.orderList} aria-busy="true">
          <span className="visually-hidden">Loading your store&apos;s orders…</span>
          {[0, 1, 2].map((i) => (
            <span key={i} className={`skeleton ${orders.orderPlaceholder}`} />
          ))}
        </div>
      )}
      {items && items.length === 0 && (
        <EmptyState icon="receipt" title={spec.empty} testId="no-store-orders">
          <p>Orders customers send from your store&apos;s BROKA page appear here and in the app.</p>
        </EmptyState>
      )}
      {items && items.length > 0 && (
        <ul className={orders.orderList} data-testid="store-orders">
          {items.map((o) => (
            <li key={o.id}>
              <Link
                href={sellerOrderPath(o.id)}
                className={`${orders.orderCard} ${o.needs_action ? orders.needsAction : ''}`}
                data-testid="store-order"
              >
                <span className={styles.optInIcon} aria-hidden="true">
                  <Icon name={o.status === 'submitted' ? 'bag' : 'receipt'} size={20} />
                </span>
                <span className={orders.orderCardBody}>
                  <span className={orders.orderCardTop}>
                    <strong>{o.buyer_name ?? 'Customer'}</strong>
                    <span className={orders.orderCardTotal}>{formatMinor(o.total_minor, o.currency)}</span>
                  </span>
                  <span className={orders.orderCardStatus}>
                    <OrderStatusBadge tone={o.needs_action ? 'action' : o.open ? 'progress' : o.status === 'completed' ? 'done' : 'ended'}>
                      {o.status_label}
                    </OrderStatusBadge>
                    {o.needs_action && <small className={orders.changed}>Needs you</small>}
                    {o.problem_reported && <small className={orders.changed}>Problem reported</small>}
                  </span>
                  <small className={orders.hint}>
                    {o.reference} · {o.first_item}
                    {o.item_count > 1 ? ` and ${o.item_count - 1} more` : ''} ·{' '}
                    {o.status === 'submitted' && o.expires_at
                      ? `reply by ${formatWhen(o.expires_at)}`
                      : formatWhen(o.updated_at)}
                  </small>
                </span>
                <Icon name="chevron" size={18} className={orders.orderCardGo} />
              </Link>
            </li>
          ))}
        </ul>
      )}
      {items && result && result.total > items.length && (
        <p className={orders.hint}>
          Showing the latest {items.length} of {result.total}. Every order is in the BROKA app.
        </p>
      )}
    </section>
  )
}

export function SellerHome() {
  const session = useSession()
  const summary = useNotificationSummary()
  const [group, setGroup] = useState<SellerGroup>('needs_action')
  const seller = summary?.seller ?? null
  const { threads, error: threadsError } = useStoreThreads(seller?.store.id ?? null)

  if (session.status === 'loading') return <p className={orders.muted}>Loading…</p>
  if (session.status === 'signed_out') {
    return (
      <SignInPanel
        title="Sign in to your store"
        lead="Use the phone number your store is registered with. We'll text you a code - no app needed."
      />
    )
  }
  if (!summary) return <p className={orders.muted}>Loading your store…</p>
  if (!seller) {
    return (
      <EmptyState
        icon="store"
        title="There's no store on this account"
        heading="h1"
        testId="no-store"
        actions={<AppButton label="Open a store in the BROKA app" />}
      >
        <p>
          Signed in as {session.user.name ?? session.user.phone}. Stores are opened in the BROKA app - then their orders
          and conversations are here too.
        </p>
      </EmptyState>
    )
  }

  const stats: Array<{ label: string; value: number; hot: boolean; onClick?: () => void; href?: string }> = [
    { label: 'New orders', value: seller.orders_new, hot: seller.orders_new > 0, onClick: () => setGroup('new') },
    {
      label: 'Orders that need you',
      value: seller.orders_needs_action,
      hot: seller.orders_needs_action > 0,
      onClick: () => setGroup('needs_action'),
    },
    {
      label: 'Customers waiting for a reply',
      value: seller.conversations_awaiting_reply,
      hot: seller.conversations_awaiting_reply > 0,
      href: sellerMessagesPath(),
    },
    { label: 'Conversations with unread messages', value: seller.conversations_unread, hot: false, href: sellerMessagesPath() },
  ]

  return (
    <section className={styles.center} aria-labelledby="store-title" data-testid="seller-home">
      <header className={account.pageHead}>
        <div>
          <h1 id="store-title">{seller.store.name}</h1>
          <p>Your store&apos;s orders and conversations - answer them here or in the BROKA app.</p>
        </div>
        <p className={orders.muted}>
          Signed in as {session.user.name ?? session.user.phone}.{' '}
          <button type="button" className={orders.linkish} onClick={() => void signOut()}>
            Sign out
          </button>
        </p>
      </header>

      {seller.orders_new > 0 && (
        <div className={`${styles.section} ${orders.needsAction}`} role="status" data-testid="unattended-orders-banner" style={{ marginBottom: 16 }}>
          <p className={styles.sectionTitle} style={{ margin: 0 }}>
            {seller.orders_new} {seller.orders_new === 1 ? 'order request is' : 'order requests are'} waiting for your reply
          </p>
          <p className={orders.muted} style={{ margin: '6px 0 12px' }}>
            Open the customer&apos;s message thread to Accept or Decline. Accepting reserves their stock for a 24-hour escrow payment window (which you can extend) and
            tells them right away to pay.
          </p>
          <div style={{ display: 'flex', gap: 10, flexWrap: 'wrap' }}>
            <Link href={`/store/seller/messages?store=${encodeURIComponent(seller.store.id)}`} className="button">
              Open order requests
            </Link>
            <button type="button" className={orders.linkish} onClick={() => setGroup('new')}>
              Show in list below
            </button>
          </div>
        </div>
      )}

      <div className={styles.statGrid} data-testid="store-stats">
        {stats.map((s) =>
          s.href ? (
            <Link key={s.label} href={s.href} className={`${styles.stat} ${s.hot ? styles.statHot : ''}`}>
              <span className={styles.statValue}>{s.value}</span>
              <span className={styles.statLabel}>{s.label}</span>
            </Link>
          ) : (
            <button
              key={s.label}
              type="button"
              className={`${styles.stat} ${styles.statButton} ${s.hot ? styles.statHot : ''}`}
              onClick={s.onClick}
            >
              <span className={styles.statValue}>{s.value}</span>
              <span className={styles.statLabel}>{s.label}</span>
            </button>
          ),
        )}
      </div>

      <NotificationOptIn context="store" />

      <SellerOrders storeId={seller.store.id} group={group} onGroup={setGroup} />

      <section className={styles.section} aria-labelledby="store-conversations-title">
        <div className={styles.sectionHead}>
          <h2 id="store-conversations-title" className={styles.sectionTitle}>
            Conversations
          </h2>
          <Link href={sellerMessagesPath()} className={orders.linkish}>
            All conversations
          </Link>
        </div>
        <SellerThreadList threads={threads} error={threadsError} limit={5} />
      </section>
      <p className={account.appNote}>
        Texts and notifications about your store go to the number you sign in with. Choose which ones on{' '}
        <Link href={notificationsPath}>Updates</Link>.
      </p>
    </section>
  )
}
