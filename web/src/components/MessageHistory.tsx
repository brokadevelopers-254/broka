// A conversation with a store as bubbles: the viewer's own on the right in
// BROKA's violet, the other side's on the left beside their sign, in days,
// with consecutive messages from one side drawn as one turn under one time
// (lib/messages.ts timelineOf). A message the browser is still sending, or
// could not send, says so under it - with Retry when sending again is safe.
// The viewer is the buyer on a store's pages, and the store in its own
// workspace (`me`); `storeName` and `storeLogo` are then the customer's.
//
// The buyer's orders with the store are part of the same conversation: each
// step - the request, the store's answer, changes, dispatch, completion -
// sits between the messages at the moment it happened, and opens the order.
import Link from 'next/link'

import { mention, type OrderStep, type Side, type ThreadMessage, timelineOf, timeLabel } from '@/lib/messages'

import { Icon } from './Icon'
import styles from './messaging.module.css'
import { StoreAvatar } from './StoreAvatar'

export interface ShownMessage extends ThreadMessage {
  /** The browser's own copy of a message, until the thread has the stored one. */
  local?: { status: 'sending' | 'sent' | 'failed'; error?: string; retryable?: boolean }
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
}) {
  const days = timelineOf(messages, steps)
  return (
    <ol className={styles.days}>
      {days.map((day) => (
        <li key={day.key} className={styles.day}>
          <p className={styles.dayLabel}>
            <span>{day.label}</span>
          </p>
          <ol className={styles.turns}>
            {day.entries.map((entry) => {
              if (entry.type === 'step') {
                const { step } = entry
                const body = (
                  <>
                    <Icon name="receipt" size={14} />
                    <span>
                      <strong>Order {step.reference}</strong> · {step.label}
                    </span>
                    <time dateTime={step.created_at ?? undefined}>{timeLabel(step.created_at)}</time>
                  </>
                )
                return (
                  <li key={entry.key} className={styles.orderStep} data-testid="order-step">
                    {stepPath ? (
                      <Link href={stepPath(step)} className={styles.orderStepLink}>
                        {body}
                      </Link>
                    ) : (
                      <span className={styles.orderStepLink}>{body}</span>
                    )}
                  </li>
                )
              }
              const { turn } = entry
              const mine = turn.role === me
              const last = turn.messages.at(-1)
              const status = last?.local?.status
              return (
                <li key={turn.key} className={`${styles.turn} ${mine ? styles.mine : styles.theirs}`}>
                  {!mine && <StoreAvatar name={storeName} logo={storeLogo} size={30} className={styles.turnAvatar} />}
                  <div className={styles.turnBody}>
                    {turn.messages.map((m, i) => (
                      <div key={m.client_msg_id ?? m.id ?? i} className={styles.message}>
                        <p
                          className={`${styles.bubble} ${m.local?.status === 'sending' ? styles.bubbleSending : ''} ${
                            m.local?.status === 'failed' ? styles.bubbleFailed : ''
                          }`}
                        >
                          {mention(m.kind) ?? m.content}
                        </p>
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
                        ) : status === 'sent' ? (
                          <span>
                            <Icon name="check" size={13} /> Sent
                          </span>
                        ) : (
                          <time dateTime={turn.at ?? undefined}>{timeLabel(turn.at)}</time>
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
