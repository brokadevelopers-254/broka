'use client'

// The account's sections as tabs, each with what is waiting in it: order
// updates not yet read, store conversations with a reply not yet read, and -
// for a store's owner - new orders and customers waiting for an answer. Read
// once when the page opens, again every minute while it is on screen and
// whenever the person comes back to the tab: the page keeps itself current;
// a notification is only for when it is closed.
import Link from 'next/link'
import { useEffect, useState } from 'react'

import { accountMessagesPath } from '@/lib/links'
import { notificationsPath, type NotificationSummary } from '@/lib/notifications'
import { ordersPath, sellerPath } from '@/lib/orders'
import { useSession } from '@/lib/session-client'
import { webFetch } from '@/lib/web-api'

import { Icon } from './Icon'
import styles from './notifications.module.css'
import nav from './store-nav.module.css'

export type AccountPage = 'orders' | 'order' | 'messages' | 'notifications' | 'seller'

const POLL_MS = 60_000

function Badge({ count, label, quiet = false }: { count: number; label: string; quiet?: boolean }) {
  if (!count) return null
  return (
    <span className={quiet ? styles.badgeQuiet : styles.badge} aria-label={label}>
      {count > 99 ? '99+' : count}
    </span>
  )
}

export function useNotificationSummary(): NotificationSummary | null {
  const session = useSession()
  const signedIn = session.status === 'signed_in'
  const [summary, setSummary] = useState<NotificationSummary | null>(null)
  useEffect(() => {
    if (!signedIn) return
    let live = true
    const read = async () => {
      const r = await webFetch<NotificationSummary>('/api/stores/notifications/summary')
      if (live && r.ok) setSummary(r.data)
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
  }, [signedIn])
  return signedIn ? summary : null
}

export function AccountTabs({ active }: { active: AccountPage }) {
  const summary = useNotificationSummary()
  const seller = summary?.seller ?? null
  const sellerAttention = seller ? seller.orders_needs_action + seller.conversations_awaiting_reply : 0
  const current = (page: AccountPage) => (active === page ? 'page' : undefined)
  return (
    <nav className={nav.accountTabs} aria-label="Your account">
      <Link href={ordersPath} className={nav.accountTab} aria-current={active === 'orders' ? 'page' : active === 'order' ? 'true' : undefined}>
        <Icon name="receipt" size={18} /> Orders
      </Link>
      <Link href={accountMessagesPath} className={nav.accountTab} aria-current={current('messages')}>
        <Icon name="chat" size={18} /> Messages
        <Badge count={summary?.conversations_unread ?? 0} label={`${summary?.conversations_unread ?? 0} with new replies`} />
      </Link>
      <Link href={notificationsPath} className={nav.accountTab} aria-current={current('notifications')}>
        <Icon name="mail" size={18} /> Updates
        <Badge count={summary?.order_updates_unread ?? 0} label={`${summary?.order_updates_unread ?? 0} unread updates`} quiet />
      </Link>
      {seller && (
        <Link href={sellerPath} className={nav.accountTab} aria-current={current('seller')}>
          <Icon name="store" size={18} /> My store
          <Badge count={sellerAttention} label={`${sellerAttention} waiting for you`} />
        </Link>
      )}
    </nav>
  )
}
