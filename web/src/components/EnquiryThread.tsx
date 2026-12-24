'use client'

// Asking a store a question from its website - about the shop, or about one
// product - and reading its replies, with no app. The same conversation the
// app shows: the store answers it from BROKA, and both sides see it there.
// Sign-in is an SMS code; there is no anonymous messaging.
//
// A message shows the moment it is sent, marked "Sending…", until the
// thread read after it carries the stored copy - which keeps the id this
// browser gave it (client_msg_id), so the two are never drawn as two. One
// that fails stays where it was, saying why, with Retry when sending it
// again is safe: the same id goes again, and the chat engine answers a
// repeat with the message it already stored (lib/messages.ts sendFailure).
//
// The thread is read again every 20 seconds while the page is on screen,
// and at once when the buyer comes back to the tab. The view follows new
// messages only while the buyer is at the latest ones: someone reading
// further up gets a "New messages" button instead of being pulled down.
//
// What is on screen is read: while the page is visible, the thread is
// marked read up to the newest of the other side's messages it shows (never
// "up to now" - a message that reached the server after the last read is
// not read). That is what the unread badges count down from, what the
// other side's "Seen" means, and what tells BROKA not to text a reminder
// about a message already seen.
//
// The same thread is the store's, in its workspace (`asStore`): the
// owner's replies go through the chat engine as the store's, to a customer
// who wrote to it first - the API checks both.
import { type ReactNode, useCallback, useEffect, useMemo, useRef, useState } from 'react'

import {
  MAX_MESSAGE_LENGTH,
  MIN_MESSAGE_LENGTH,
  type OrderStep,
  sendFailure,
  type Side,
  type ThreadMessage,
} from '@/lib/messages'
import { orderPath, type Order, sellerOrderPath } from '@/lib/orders'
import { refreshSession, useSession } from '@/lib/session-client'
import { newKey, webFetch } from '@/lib/web-api'

import { cardsFrom } from '@/lib/thread-shape'

import { Icon } from './Icon'
import { MessageComposer } from './MessageComposer'
import { MessageHistory, type ShownMessage } from './MessageHistory'
import styles from './messaging.module.css'
import { NotificationOptIn } from './NotificationOptIn'
import { SignInPanel } from './SignInPanel'
import { StoreReviewForm } from './StoreReviewForm'

const POLL_MS = 20_000
/** Within this of the newest message, the view keeps following new ones. */
const NEAR_LATEST_PX = 140

interface Pending {
  /** The client_msg_id it is sent with. */
  id: string
  content: string
  status: 'sending' | 'sent' | 'failed'
  /** When the buyer sent it. */
  at: string
  serverId?: string | null
  error?: string
  retryable?: boolean
}

const draftKey = (storeId: string, listingId?: string, buyerId?: string) =>
  buyerId
    ? `broka_reply_draft:${storeId}:${listingId ?? 'store'}:${buyerId}`
    : `broka_enquiry_draft:${storeId}:${listingId ?? 'store'}`

function readDraft(key: string): string {
  try {
    return (sessionStorage.getItem(key) ?? '').slice(0, MAX_MESSAGE_LENGTH)
  } catch {
    return ''
  }
}

/** What the buyer was writing survives a look at the product and back -
 *  in this tab only. */
function writeDraft(key: string, text: string) {
  try {
    if (text) sessionStorage.setItem(key, text)
    else sessionStorage.removeItem(key)
  } catch {
    // Private mode: kept on this page only.
  }
}

const media = (query: string) => typeof window.matchMedia === 'function' && window.matchMedia(query).matches
const smoothly = (): ScrollBehavior => (media('(prefers-reduced-motion: reduce)') ? 'auto' : 'smooth')

/** A message's identity across the browser's copy and the stored one. */
const keyOf = (m: ShownMessage, i: number) => (m.client_msg_id ? `c:${m.client_msg_id}` : m.id ? `m:${m.id}` : `i:${i}`)

function sameSteps(a: OrderStep[], b: OrderStep[]): boolean {
  return a.length === b.length && a.every((s, i) => s.id === b[i]!.id && s.label === b[i]!.label)
}

function sameThread(a: ThreadMessage[] | null, b: ThreadMessage[]): boolean {
  if (!a || a.length !== b.length) return false
  return a.every((m, i) => {
    const n = b[i]!
    return (
      m.id === n.id &&
      m.content === n.content &&
      m.kind === n.kind &&
      m.created_at === n.created_at &&
      (m.store_order_id ?? null) === (n.store_order_id ?? null)
    )
  })
}

/** The thread as read, then this browser's messages it doesn't have yet. */
function shownMessages(messages: ThreadMessage[] | null, pending: Pending[], me: Side): ShownMessage[] {
  const shown: ShownMessage[] = [...(messages ?? [])]
  const ids = new Set(shown.map((m) => m.id).filter(Boolean))
  const clientIds = new Set(shown.map((m) => m.client_msg_id).filter(Boolean))
  for (const p of pending) {
    if (clientIds.has(p.id) || (p.serverId && ids.has(p.serverId))) continue
    shown.push({
      id: null,
      role: me,
      content: p.content,
      kind: 'text',
      created_at: p.at,
      client_msg_id: p.id,
      local: { status: p.status, error: p.error, retryable: p.retryable },
    })
  }
  return shown
}

const ORDER_ACTION_ROUTES: Record<string, string> = {
  start_preparing: 'preparing',
  mark_ready: 'ready',
  mark_delivered: 'delivered',
  confirm_received: 'received',
  report_problem: 'problem',
  reject_proposal: 'reject-proposal',
  request_payment_extension: 'payment-extension-request',
  approve_payment_extension: 'payment-extension',
}

const STARTERS = {
  product: ['Is it still available?', 'How much is delivery to my area?', 'When could I get it?'],
  store: ['Do you deliver to my area?', 'When are you open?', 'Can you help me find something?'],
}

/** The store's own side of a conversation: which customer it is with. */
export interface StoreSide {
  buyerId: string
  buyerName: string
}

/** Where the thread is read, sent and marked read: the buyer's side, or -
 *  with the customer's id - the store's. */
function endpoints(storeId: string, listingId: string | undefined, buyerId: string | undefined) {
  if (buyerId) {
    const q = new URLSearchParams({ store: storeId, buyer: buyerId })
    if (listingId) q.set('product', listingId)
    const conversation = { store: storeId, buyer: buyerId, product: listingId }
    return {
      thread: `/api/stores/seller/conversations/thread?${q}`,
      send: '/api/stores/seller/conversations/reply',
      sendBody: (content: string, clientId: string, me: string) => ({ ...conversation, content, client_msg_id: clientId, me }),
      read: '/api/stores/seller/conversations/read',
      readBody: (upTo: string) => ({ ...conversation, up_to_message_id: upTo }),
    }
  }
  const base = `/api/stores/${encodeURIComponent(storeId)}/enquiries`
  return {
    thread: `${base}${listingId ? `?listing=${encodeURIComponent(listingId)}` : ''}`,
    send: base,
    sendBody: (content: string, clientId: string) => ({ content, listing_id: listingId, client_msg_id: clientId }),
    read: `${base}/read`,
    readBody: (upTo: string) => ({ listing_id: listingId, up_to_message_id: upTo }),
  }
}

export function EnquiryThread({
  storeId,
  storeName,
  storeLogo = null,
  responseMinutes = null,
  listingId,
  productName,
  header,
  onActivity,
  asStore,
  focusOrderId = null,
}: {
  storeId: string
  storeName: string
  storeLogo?: string | null
  /** Measured average reply time in minutes, when provided by the API. */
  responseMinutes?: number | null
  listingId?: string
  productName?: string
  /** The conversation's header (ConversationHeader): who, and what about. */
  header?: ReactNode
  /** The conversation moved - a message sent, or new ones read - so a list of conversations can catch up. */
  onActivity?: () => void
  /** The store's owner answering this customer, in the store's workspace. */
  asStore?: StoreSide
  /** Order card to bring into view when arriving from a link or push alert. */
  focusOrderId?: string | null
}) {
  const session = useSession()
  const signedIn = session.status === 'signed_in'
  const userId = signedIn ? session.user.id : null
  const me: Side = asStore ? 'seller' : 'buyer'
  const them: Side = asStore ? 'buyer' : 'seller'
  /** Who the messages are with, as the page names them. */
  const otherName = asStore ? asStore.buyerName : storeName
  const [messages, setMessages] = useState<ThreadMessage[] | null>(null)
  // The buyer's orders with the store, step by step, between the messages.
  const [steps, setSteps] = useState<OrderStep[]>([])
  const [cards, setCards] = useState<Record<string, Order>>({})
  const [loadError, setLoadError] = useState<string | null>(null)
  const [pending, setPending] = useState<Pending[]>([])
  const draftAt = draftKey(storeId, listingId, asStore?.buyerId)
  const [text, setText] = useState(() => readDraft(draftAt))
  const [unseen, setUnseen] = useState(false)
  const customerId = asStore?.buyerId
  const api = useMemo(() => endpoints(storeId, listingId, customerId), [storeId, listingId, customerId])

  const historyRef = useRef<HTMLDivElement>(null)
  const endRef = useRef<HTMLDivElement>(null)
  const inputRef = useRef<HTMLTextAreaElement>(null)
  const nearLatest = useRef(true)
  const typing = useRef(false)
  const reading = useRef(false)
  const readAgain = useRef(false)
  const lastRead = useRef(0)
  const sending = useRef(false)
  // One id per message being written: a retry after a dropped connection is
  // the same message, not a second one (the chat engine dedupes on it).
  const nextId = useRef<string>(newKey())
  const latestKey = useRef<string | null>(null)
  // How to scroll once the next newest message is drawn: straight there
  // when the thread first opens, smoothly after the buyer sends.
  const follow = useRef<ScrollBehavior | null>('auto')
  const focusedOrder = useRef<string | null>(null)
  const activity = useRef(onActivity)
  useEffect(() => {
    activity.current = onActivity
  }, [onActivity])

  // The message list itself is the scroll box on every screen (phone and
  // desktop alike: the header and composer sit outside it in a fixed-height
  // column), so scrolling never slides a message underneath the composer.
  const isNearLatest = useCallback((): boolean => {
    const el = historyRef.current
    if (!el) return true
    return el.scrollHeight - el.scrollTop - el.clientHeight <= NEAR_LATEST_PX
  }, [])

  const scrollToLatest = useCallback((behavior: ScrollBehavior) => {
    const el = historyRef.current
    if (!el) return
    if (typeof el.scrollTo === 'function') el.scrollTo({ top: el.scrollHeight, behavior })
    else el.scrollTop = el.scrollHeight
    nearLatest.current = true
  }, [])

  // Reads the thread; a read asked for while one is under way runs after it
  // instead of beside it, so a reply is never missed and never doubled.
  const read = useCallback(async () => {
    if (reading.current) {
      readAgain.current = true
      return
    }
    reading.current = true
    try {
      do {
        readAgain.current = false
        const r = await webFetch<{ messages: ThreadMessage[]; steps?: OrderStep[]; cards?: Record<string, Order> }>(api.thread)
        lastRead.current = Date.now()
        if (r.ok) {
          const next = Array.isArray(r.data.messages) ? r.data.messages : []
          setLoadError(null)
          setMessages((prev) => (sameThread(prev, next) ? prev : next))
          const nextCards = cardsFrom(r.data.cards)
          if (Object.keys(nextCards).length) setCards((prev) => ({ ...prev, ...nextCards }))
          // A renewed session leaves the steps for the next read: keep the
          // ones on screen rather than blink them away.
          if (Array.isArray(r.data.steps)) {
            const nextSteps = r.data.steps
            setSteps((prev) => (nextSteps.length === 0 && prev.length > 0 ? prev : sameSteps(prev, nextSteps) ? prev : nextSteps))
          }
        } else if (r.status === 401) {
          void refreshSession()
        } else {
          setLoadError(r.error.message)
        }
      } while (readAgain.current)
    } finally {
      reading.current = false
    }
  }, [api])

  // Reads the thread once signed in, and again while the page is on screen,
  // so the store's reply appears without a reload.
  useEffect(() => {
    if (!signedIn) return
    void read()
    const t = setInterval(() => {
      if (document.visibilityState === 'visible') void read()
    }, POLL_MS)
    const onVisible = () => {
      if (document.visibilityState === 'visible' && Date.now() - lastRead.current > 5_000) void read()
    }
    document.addEventListener('visibilitychange', onVisible)
    return () => {
      clearInterval(t)
      document.removeEventListener('visibilitychange', onVisible)
    }
  }, [signedIn, read])

  useEffect(() => {
    writeDraft(draftAt, text)
  }, [draftAt, text])

  // Where the buyer is in the thread: following the newest, or reading back.
  useEffect(() => {
    if (!signedIn) return
    const el = historyRef.current
    const onScroll = () => {
      nearLatest.current = isNearLatest()
      if (nearLatest.current) setUnseen(false)
    }
    el?.addEventListener('scroll', onScroll, { passive: true })
    window.addEventListener('scroll', onScroll, { passive: true })
    return () => {
      el?.removeEventListener('scroll', onScroll)
      window.removeEventListener('scroll', onScroll)
    }
  }, [signedIn, isNearLatest])

  // A phone's keyboard opening shrinks the screen: keep the newest message
  // in sight above it, if that is where the buyer was.
  useEffect(() => {
    const viewport = window.visualViewport
    if (!viewport) return
    const onResize = () => {
      if (typing.current && nearLatest.current) scrollToLatest('auto')
    }
    viewport.addEventListener('resize', onResize)
    return () => viewport.removeEventListener('resize', onResize)
  }, [scrollToLatest])

  const shown = useMemo(() => shownMessages(messages, pending, me), [messages, pending, me])
  const last = shown.at(-1)
  const lastKey = last ? keyOf(last, shown.length - 1) : null
  const lastRole = last?.role ?? null

  // Read while it is on screen: up to the newest of the other side's
  // messages this page shows, once per message, and only while the page is
  // visible - a thread polled in a background tab has been read by no one.
  const newestTheirs = useMemo(() => {
    for (let i = (messages?.length ?? 0) - 1; i >= 0; i--) {
      const m = messages![i]!
      if (m.role === them && m.id) return m.id
    }
    return null
  }, [messages, them])
  const marked = useRef<string | null>(null)
  const markTarget = useRef<string | null>(null)
  const marking = useRef(false)
  useEffect(() => {
    if (!signedIn || !newestTheirs) return
    markTarget.current = newestTheirs
    const mark = async () => {
      // One at a time; a newer message that arrived meanwhile is marked next.
      while (
        document.visibilityState === 'visible' &&
        !marking.current &&
        markTarget.current &&
        marked.current !== markTarget.current
      ) {
        marking.current = true
        const upTo = markTarget.current
        const r = await webFetch(api.read, { method: 'POST', body: api.readBody(upTo) })
        marking.current = false
        if (!r.ok) return
        marked.current = upTo
        activity.current?.()
      }
    }
    void mark()
    const onVisible = () => void mark()
    document.addEventListener('visibilitychange', onVisible)
    return () => document.removeEventListener('visibilitychange', onVisible)
  }, [signedIn, newestTheirs, api])

  // A new newest message: follow it, or - reading further up - say so.
  useEffect(() => {
    if (!lastKey || lastKey === latestKey.current) return
    if (focusOrderId && focusedOrder.current !== focusOrderId) return
    const first = latestKey.current === null
    latestKey.current = lastKey
    const behavior = follow.current
    follow.current = null
    if (!first && lastRole === them) activity.current?.()
    if (behavior || nearLatest.current) {
      scrollToLatest(behavior ?? smoothly())
      return
    }
    // The flag follows the scroll position, which only the browser knows.
    const t = setTimeout(() => setUnseen(true), 0)
    return () => clearTimeout(t)
  }, [lastKey, lastRole, them, scrollToLatest, focusOrderId])

  // Opened from a notification or link about one order: jump straight to
  // that card instead of the bottom of the thread.
  useEffect(() => {
    if (!focusOrderId || messages === null || focusedOrder.current === focusOrderId) return
    const el = document.getElementById(`order-card-${focusOrderId}`)
    if (!el) return
    focusedOrder.current = focusOrderId
    nearLatest.current = false
    if (typeof el.scrollIntoView === 'function') el.scrollIntoView({ block: 'center', behavior: 'auto' })
  }, [focusOrderId, messages, cards])

  const handleOrderAction = useCallback(
    async (orderId: string, action: string, body?: Record<string, unknown>) => {
      const seg = ORDER_ACTION_ROUTES[action] ?? action
      const base = asStore ? '/api/stores/seller/orders' : '/api/stores/orders'
      const r = await webFetch<Order>(`${base}/${encodeURIComponent(orderId)}/${seg}`, {
        method: 'POST',
        body: body ?? {},
      })
      if (!r.ok) {
        if (r.status === 401) void refreshSession()
        throw new Error(r.error?.message || "Couldn't update the order just now.")
      }
      if (r.data && typeof r.data.id === 'string') setCards((prev) => ({ ...prev, [orderId]: r.data }))
      activity.current?.()
    },
    [asStore],
  )

  const deliver = useCallback(
    async (id: string, content: string) => {
      sending.current = true
      setPending((list) => list.map((p) => (p.id === id ? { ...p, status: 'sending', error: undefined } : p)))
      const r = await webFetch<{ message?: { id?: unknown } }>(api.send, {
        method: 'POST',
        body: api.sendBody(content, id, userId ?? ''),
      })
      sending.current = false
      if (r.ok) {
        const serverId = typeof r.data?.message?.id === 'string' ? r.data.message.id : null
        setPending((list) => list.map((p) => (p.id === id ? { ...p, status: 'sent', serverId } : p)))
        activity.current?.()
        void read()
        return
      }
      if (r.status === 401) {
        // Signed out meanwhile: the sign-in step shows, and the message
        // waits in the box for after it.
        setPending((list) => list.filter((p) => p.id !== id))
        setText((t) => (t.trim() ? t : content))
        void refreshSession()
        return
      }
      const failure = sendFailure(r.status, r.error)
      setPending((list) =>
        list.map((p) => (p.id === id ? { ...p, status: 'failed', error: failure.message, retryable: failure.retryable } : p)),
      )
    },
    [api, userId, read],
  )

  const busy = pending.some((p) => p.status === 'sending')

  // A message that fails grows by its reason and its Retry, below what was
  // in view: brought into view - on a phone they were left under the box
  // pinned along the bottom - unless the buyer has scrolled away.
  const failures = pending.filter((p) => p.status === 'failed').length
  useEffect(() => {
    if (failures && nearLatest.current) scrollToLatest(smoothly())
  }, [failures, scrollToLatest])

  const submit = () => {
    const content = text.trim()
    if (sending.current || content.length < MIN_MESSAGE_LENGTH) return
    const id = nextId.current
    nextId.current = newKey()
    setPending((list) => [...list, { id, content, status: 'sending', at: new Date().toISOString() }])
    setText('')
    follow.current = smoothly()
    void deliver(id, content)
  }

  const retry = (id: string) => {
    const p = pending.find((x) => x.id === id)
    if (!p || sending.current) return
    follow.current = smoothly()
    void deliver(id, p.content)
  }

  const edit = (id: string) => {
    const p = pending.find((x) => x.id === id)
    if (!p) return
    setPending((list) => list.filter((x) => x.id !== id))
    setText((t) => (t.trim() ? `${t.trimEnd()}\n${p.content}` : p.content))
    inputRef.current?.focus()
  }

  const title = asStore
    ? `Conversation with ${asStore.buyerName}${productName ? ` about ${productName}` : ''}`
    : productName
      ? `Ask ${storeName} about ${productName}`
      : `Message ${storeName}`

  if (session.status !== 'signed_in') {
    return (
      <section className={styles.thread} aria-labelledby="enquiry-title" data-testid="enquiry-thread">
        <h2 id="enquiry-title" className="visually-hidden">
          {title}
        </h2>
        {header}
        {session.status === 'loading' ? (
          <div className={styles.history} aria-busy="true">
            <HistoryPlaceholder />
          </div>
        ) : (
          <div className={styles.signIn}>
            {asStore ? (
              <SignInPanel
                title="Sign in to answer your customers"
                lead="Use the phone number your store is registered with. We'll text you a code - no app needed."
                codeInputVariant="segmented"
              />
            ) : (
              <SignInPanel
                title={`Sign in to message ${storeName}`}
                lead="We'll text you a code - no app needed. The store replies here and in the BROKA app."
                codeInputVariant="segmented"
              />
            )}
          </div>
        )}
      </section>
    )
  }

  return (
    <section className={styles.thread} aria-labelledby="enquiry-title" data-testid="enquiry-thread">
      <h2 id="enquiry-title" className="visually-hidden">
        {title}
      </h2>
      {header}
      <div
        ref={historyRef}
        className={styles.history}
        role="log"
        aria-label={`Messages with ${otherName}`}
        aria-busy={messages === null}
      >
        {messages === null && !loadError && <HistoryPlaceholder />}
        {messages === null && loadError && (
          <div className={styles.loadError} role="alert">
            <p>{loadError}</p>
            <button type="button" className="button button--ghost" onClick={() => void read()}>
              Try again
            </button>
          </div>
        )}
        {messages !== null && shown.length === 0 && asStore && (
          <div className={styles.emptyThread}>
            <span className={styles.emptyIcon} aria-hidden="true">
              <Icon name="chat" size={28} />
            </span>
            <p className={styles.emptyTitle}>No messages here yet</p>
            <p className={styles.emptyText}>
              When {asStore.buyerName} writes to your store, the conversation shows here and in the BROKA app.
            </p>
          </div>
        )}
        {messages !== null && shown.length === 0 && !asStore && (
          <div className={styles.emptyThread}>
            <span className={styles.emptyIcon} aria-hidden="true">
              <Icon name="chat" size={28} />
            </span>
            <p className={styles.emptyTitle}>
              {productName ? `Ask about ${productName}` : `Start a conversation with ${storeName}`}
            </p>
            <p className={styles.emptyText}>
              No messages yet. Ask about stock, delivery or sizes - {storeName} replies here and in the BROKA app.
            </p>
            <div className={styles.starters} role="group" aria-label="Start with">
              {STARTERS[productName ? 'product' : 'store'].map((s) => (
                <button
                  key={s}
                  type="button"
                  onClick={() => {
                    setText(s)
                    inputRef.current?.focus()
                  }}
                >
                  {s}
                </button>
              ))}
            </div>
          </div>
        )}
        {(shown.length > 0 || steps.length > 0) && (
          <MessageHistory
            messages={shown}
            steps={steps}
            stepPath={(s) => (asStore ? sellerOrderPath(s.order_id) : orderPath(s.order_id))}
            storeName={otherName}
            storeLogo={asStore ? null : storeLogo}
            onRetry={retry}
            onEdit={edit}
            me={me}
            cards={cards}
            onOrderAction={handleOrderAction}
            focusOrderId={focusOrderId}
            orderHref={(id) => (asStore ? sellerOrderPath(id) : orderPath(id))}
          />
        )}
        {messages !== null && loadError && (
          <p className={styles.refreshNote} role="status">
            Couldn&apos;t check for new messages just now - trying again shortly.
          </p>
        )}
        {/* Once the buyer has written: set reply-time expectations, invite them
            to review the store (as in the BROKA app chat), and offer browser /
            Home Screen notifications for instant replies. */}
        {!asStore && shown.some((m) => m.role === 'buyer') && (
          <div className={styles.threadSummaryCard}>
            <p className={styles.replyExpectation} role="status" data-testid="reply-expectation">
              <Icon name="clock" size={14} />
              <span>
                {responseMinutes && responseMinutes > 0
                  ? responseMinutes < 60
                    ? `${storeName} usually replies within ${Math.round(responseMinutes)} min. We'll alert you when they reply.`
                    : `${storeName} usually replies within ~${Math.round(responseMinutes / 60)}h. We'll alert you when they reply.`
                  : `We'll text you when ${storeName} replies — turn on notifications below for instant alerts.`}
              </span>
            </p>
            <div className={styles.threadReview}>
              <StoreReviewForm
                storeId={storeId}
                storeName={storeName}
                label={`You can review ${storeName}`}
                variant="inline"
              />
            </div>
            <div className={styles.threadOptIn}>
              <NotificationOptIn context="messages" />
            </div>
          </div>
        )}
        <div ref={endRef} className={styles.end} aria-hidden="true" />
      </div>
      <div className={styles.composerDock}>
        {unseen && (
          <button
            type="button"
            className={styles.unseen}
            onClick={() => {
              scrollToLatest(smoothly())
              setUnseen(false)
            }}
          >
            <Icon name="down" size={16} /> New messages
          </button>
        )}
        <MessageComposer
          value={text}
          onChange={setText}
          onSend={submit}
          sending={busy}
          storeName={otherName}
          inputRef={inputRef}
          onFocusChange={(focused) => {
            typing.current = focused
          }}
          note={
            asStore
              ? `${asStore.buyerName} sees your reply here and in the BROKA app. Never ask for payment to a number or a link in a chat - agree the order on BROKA first.`
              : undefined
          }
        />
      </div>
    </section>
  )
}

function HistoryPlaceholder() {
  return (
    <div className={styles.placeholder}>
      <span className="visually-hidden">Loading the conversation…</span>
      <span className={`skeleton ${styles.placeholderTheirs}`} />
      <span className={`skeleton ${styles.placeholderMine}`} />
      <span className={`skeleton ${styles.placeholderTheirs}`} />
    </div>
  )
}
