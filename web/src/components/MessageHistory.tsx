// A conversation with a store as bubbles: the viewer's own on the right in
// BROKA's violet, the other side's on the left beside their sign, in days,
// with consecutive messages from one side drawn as one turn under one time
// (lib/messages.ts timelineOf). A message the browser is still sending, or
// could not send, says so under it - with Retry when sending again is safe.
// Sent messages show a single check; Seen (double cyan check) appears only
// when the API explicitly provides read_at or is_read.
// The viewer is the buyer on a store's pages, and the store in its own
// workspace (`me`); `storeName` and `storeLogo` are then the customer's.
//
// The buyer's orders with the store are part of the same conversation: each
// step - the request, the store's answer, changes, dispatch, completion -
// sits between the messages as a tone-coded status card and opens the order.
import Link from 'next/link'

import {
  groupTimelineEntries,
  mention,
  type OrderStep,
  orderStepMeta,
  type Side,
  type ThreadMessage,
  timelineOf,
  timeLabel,
} from '@/lib/messages'

import type { Order } from '@/lib/orders'
import type { EscrowProvider } from '@/lib/escrow-providers'

import { Icon } from './Icon'
import styles from './messaging.module.css'
import { OrderRequestCard } from './OrderRequestCard'
import { StoreAvatar } from './StoreAvatar'

export interface ShownMessage extends ThreadMessage {
  /** The browser's own copy of a message, until the thread has the stored one. */
  local?: { status: 'sending' | 'sent' | 'failed'; error?: string; retryable?: boolean }
}

function DoubleCheckIcon() {
  return (
    <svg
      width="15"
      height="13"
      viewBox="0 0 18 14"
      fill="none"
      stroke="currentColor"
      strokeWidth="1.9"
      strokeLinecap="round"
      strokeLinejoin="round"
      aria-hidden="true"
      focusable="false"
    >
      <path d="M1.5 7.5 4.8 10.8 11.2 3.4" />
      <path d="M6.8 7.5 10.1 10.8 16.5 3.4" />
    </svg>
  )
}

export function MessageHistory({
  messages,
  steps = [],
  stepPath,
  storeName,
  storeLogo,
  onRetry,
  onEdit,
  me = 'buyer',
  cards,
  onOrderAction,
  focusOrderId,
  orderHref,
  orderProviders,
}: {
  messages: ShownMessage[]
  /** The buyer's orders with the store, step by step (GET /orders/timeline). */
  steps?: OrderStep[]
  /** Where a step's order opens for this viewer. */
  stepPath?: (step: OrderStep) => string
  /** The other side's name: the store's - or, in the store's workspace, the customer's. */
  storeName: string
  storeLogo: string | null
  onRetry: (clientId: string) => void
  onEdit: (clientId: string) => void
  /** Whose screen this is. */
  me?: Side
  /** Live order cards by order id, for order_request summary messages. */
  cards?: Record<string, Order>
  onOrderAction?: (orderId: string, action: string, body?: Record<string, unknown>) => Promise<void>
  focusOrderId?: string | null
  orderHref?: (orderId: string) => string
  orderProviders?: EscrowProvider[]
}) {
  // Orders that already show as a live card in the thread don't repeat a
  // separate read-only step group for the same events.
  const cardIds = new Set(
    onOrderAction
      ? messages.filter((m) => m.kind === 'order_request' && m.store_order_id).map((m) => m.store_order_id!)
      : [],
  )
  const visibleSteps = cardIds.size ? steps.filter((s) => !cardIds.has(s.order_id)) : steps
  const days = timelineOf(messages, visibleSteps)
  return (
    <ol className={styles.days}>
      {days.map((day) => (
        <li key={day.key} className={styles.day}>
          <p className={styles.dayLabel}>
            <span>{day.label}</span>
          </p>
          <ol className={styles.turns}>
            {groupTimelineEntries(day.entries).map((entry) => {
              if (entry.type === 'steps') {
                const first = entry.steps[0]!
                const last = entry.steps.at(-1)!
                return (
                  <li key={entry.key} className={styles.orderGroup} data-testid="order-group">
                    <div className={styles.orderGroupHead}>
                      <span className={styles.orderGroupTitle}>
                        <Icon name="receipt" size={14} aria-hidden="true" />
                        <strong>Order {first.reference}</strong>
                      </span>
                      {stepPath && (
                        <Link href={stepPath(last)} className={styles.orderGroupLink}>
                          View order <Icon name="chevron" size={13} />
                        </Link>
                      )}
                    </div>
                    <ol className={styles.orderGroupList}>
                      {entry.steps.map((step) => {
                        const meta = orderStepMeta(step.kind)
                        const row = (
                          <>
                            <span className={styles.orderStepIcon} data-tone={meta.tone} aria-hidden="true">
                              <Icon name={meta.icon} size={14} />
                            </span>
                            <span className={styles.orderStepBody}>
                              <span className={styles.orderStepText}>{step.label}</span>
                              <span className={styles.orderStepMeta}>
                                <span className={styles.orderStepTag} data-tone={meta.tone}>
                                  {meta.tag}
                                </span>
                                <time dateTime={step.created_at ?? undefined}>{timeLabel(step.created_at)}</time>
                              </span>
                            </span>
                          </>
                        )
                        return (
                          <li key={step.id} className={styles.orderRow} data-testid="order-step" data-tone={meta.tone}>
                            {stepPath ? (
                              <Link href={stepPath(step)} className={styles.orderRowLink}>
                                {row}
                              </Link>
                            ) : (
                              <span className={styles.orderRowLink}>{row}</span>
                            )}
                          </li>
                        )
                      })}
                    </ol>
                  </li>
                )
              }
              const { turn } = entry
              const mine = turn.role === me
              const last = turn.messages.at(-1)
              const status = last?.local?.status
              const seen = mine && Boolean(last?.is_read || last?.read_at)
              const clockText = timeLabel(turn.at)
              return (
                <li key={turn.key} className={`${styles.turn} ${mine ? styles.mine : styles.theirs}`}>
                  {!mine && <StoreAvatar name={storeName} logo={storeLogo} size={30} className={styles.turnAvatar} />}
                  <div className={styles.turnBody}>
                    {turn.messages.map((m, i) => (
                      <div key={m.client_msg_id ?? m.id ?? i} className={styles.message}>
                        {m.kind === 'order_request' && m.store_order_id && onOrderAction ? (
                          <div id={`order-card-${m.store_order_id}`}>
                            <OrderRequestCard
                              card={cards?.[m.store_order_id]}
                              fallbackText={m.content}
                              onAction={(action, body) => onOrderAction(m.store_order_id!, action, body)}
                              orderHref={orderHref?.(m.store_order_id)}
                              highlighted={focusOrderId === m.store_order_id}
                              providers={orderProviders}
                            />
                          </div>
                        ) : (
                          <p
                            className={`${styles.bubble} ${m.local?.status === 'sending' ? styles.bubbleSending : ''} ${
                              m.local?.status === 'failed' ? styles.bubbleFailed : ''
                            }`}
                          >
                            {mention(m.kind) ?? m.content}
                          </p>
                        )}
                        {m.local?.status === 'failed' && m.client_msg_id && (
                          <div className={styles.failed}>
                            <p role="alert">
                              <Icon name="alert" size={15} /> {m.local.error}
                            </p>
                            <span className={styles.failedActions}>
                              {m.local.retryable && (
                                <button type="button" onClick={() => onRetry(m.client_msg_id!)}>
                                  Retry
                                </button>
                              )}
                              <button type="button" onClick={() => onEdit(m.client_msg_id!)}>
                                Edit
                              </button>
                            </span>
                          </div>
                        )}
                      </div>
                    ))}
                    {status !== 'failed' && (
                      <p className={styles.meta}>
                        <span>{mine ? 'You' : storeName}</span>
                        {' · '}
                        {status === 'sending' ? (
                          <span className={styles.sendingNote}>
                            <span className={styles.spinner} aria-hidden="true" />
                            Sending…
                          </span>
                        ) : mine ? (
                          <span
                            className={seen ? styles.receiptSeen : styles.receiptSent}
                            data-testid={seen ? 'message-seen' : 'message-sent'}
                          >
                            {seen ? <DoubleCheckIcon /> : <Icon name="check" size={13} />}
                            {seen ? 'Seen' : 'Sent'}
                            {clockText ? (
                              <>
                                {' · '}
                                <time dateTime={turn.at ?? undefined}>{clockText}</time>
                              </>
                            ) : null}
                          </span>
                        ) : (
                          <time dateTime={turn.at ?? undefined}>{clockText}</time>
                        )}
                      </p>
                    )}
                  </div>
                </li>
              )
            })}
          </ol>
        </li>
      ))}
    </ol>
  )
}
