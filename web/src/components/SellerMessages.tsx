'use client'

// The store's conversations with its customers, answered from the website:
// /store/seller/messages, and one conversation with ?store=&buyer=&product=
// (the address a reminder text and a browser notification open). On a wide
// screen the conversations are down the side - customers waiting for a
// reply first - with the open one beside them; on a phone, the list, and a
// conversation as its own chat screen with the way back to the list.
//
// The open conversation is the same thread the app shows the store
// (EnquiryThread with `asStore`): replies go through the chat engine as the
// store's - the API checks the caller owns the store and only lets it answer
// a customer who wrote to it - and reading it on screen marks it read.
import Link from 'next/link'
import { useState } from 'react'

import { sellerMessagesPath, sellerPath } from '@/lib/orders'
import { threadKey } from '@/lib/seller'
import { useSession } from '@/lib/session-client'

import account from './account.module.css'
import { useNotificationSummary } from './AccountTabs'
import { EmptyState } from './EmptyState'
import { EnquiryThread } from './EnquiryThread'
import { Icon } from './Icon'
import { useWide } from './MessagingWorkspace'
import messaging from './messaging.module.css'
import { NotificationOptIn } from './NotificationOptIn'
import styles from './notifications.module.css'
import orders from './orders.module.css'
import { SellerThreadList, useStoreThreads } from './SellerThreads'
import { SignInPanel } from './SignInPanel'
import { StoreAvatar } from './StoreAvatar'

export function SellerMessages({ store, buyer, product, order }: { store?: string; buyer?: string; product?: string; order?: string }) {
  const session = useSession()
  const summary = useNotificationSummary()
  const wide = useWide()
  // Bumped when the open conversation moves, so the list catches up.
  const [version, setVersion] = useState(0)
  const ownStore = summary?.seller?.store ?? null
  const storeId = store ?? ownStore?.id ?? null
  const { threads, error } = useStoreThreads(session.status === 'signed_in' ? storeId : null, version)

  if (session.status === 'loading') return <p className={orders.muted}>Loading…</p>
  if (session.status === 'signed_out') {
    return (
      <SignInPanel
        title="Sign in to answer your customers"
        lead="Use the phone number your store is registered with. We'll text you a code - no app needed."
      />
    )
  }
  if (!storeId) {
    if (!summary) return <p className={orders.muted}>Loading your store…</p>
    return (
      <EmptyState icon="store" title="There's no store on this account" heading="h1" testId="no-store">
        <p>Stores are opened in the BROKA app - then their conversations with customers are here too.</p>
      </EmptyState>
    )
  }

  const activeKey = buyer ? threadKey({ listing_id: product ?? null, store_id: storeId, buyer_id: buyer }) : null
  const active = activeKey ? (threads?.items.find((t) => threadKey(t) === activeKey) ?? null) : null
  const buyerName = active?.buyer_name ?? 'Customer'
  const storeName = ownStore && ownStore.id === storeId ? ownStore.name : 'Your store'
  const showList = wide || !activeKey
  const showThread = Boolean(activeKey && buyer)

  const list = (
    <SellerThreadList threads={threads} error={error} activeKey={activeKey} />
  )

  return (
    <section aria-labelledby="store-messages-title" data-testid="seller-messages">
      <header className={account.pageHead}>
        <div>
          <h1 id="store-messages-title">Conversations</h1>
          <p>
            {storeName}&apos;s customers - {threads?.awaiting_reply ? `${threads.awaiting_reply} waiting for a reply` : 'none waiting for a reply'}.
          </p>
        </div>
        <Link href={sellerPath} className={orders.linkish}>
          Your store&apos;s orders
        </Link>
      </header>
      {!showThread && (
        <div className={styles.section}>
          <NotificationOptIn context="store" />
        </div>
      )}
      {showList && !showThread && <div className={styles.section}>{list}</div>}
      {showThread && (
        <div className={`${messaging.workspace} ${wide ? '' : messaging.workspaceSolo}`}>
          {wide && (
            <aside className={messaging.listPanel} aria-labelledby="customers-title">
              <div className={messaging.listHead}>
                <h2 id="customers-title">Customers</h2>
                <p>Waiting for a reply first</p>
              </div>
              <div className={messaging.listScroll}>{list}</div>
            </aside>
          )}
          <div className={messaging.chatPanel}>
            <EnquiryThread
              // A different conversation is a different thread: nothing of
              // the last one's messages, draft or scroll position carries over.
              key={activeKey!}
              storeId={storeId}
              storeName={storeName}
              listingId={product}
              productName={active?.listing_name ?? undefined}
              asStore={{ buyerId: buyer!, buyerName }}
              focusOrderId={order}
              onActivity={() => setVersion((v) => v + 1)}
              header={
                <div className={messaging.chatTop}>
                  <header className={messaging.chatHead}>
                    <Link href={sellerMessagesPath()} className={messaging.backButton} aria-label="All conversations">
                      <Icon name="back" size={20} />
                    </Link>
                    <span className={messaging.identity}>
                      <StoreAvatar name={buyerName} logo={null} size={40} />
                      <span className={messaging.identityText}>
                        <strong>{buyerName}</strong>
                        <small>{active?.listing_name ? `About ${active.listing_name}` : 'Store conversation'}</small>
                      </span>
                    </span>
                  </header>
                </div>
              }
            />
          </div>
        </div>
      )}
      <p className={account.appNote}>The same conversations are in the BROKA app, with photos and voice notes.</p>
    </section>
  )
}
