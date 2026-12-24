'use client'

// A store order request as a live card inside the conversation. Checkout
// posts its summary as an `order_request` chat message; this card reads the
// live order state (items, delivery, preferred payment, allowed_actions)
// and gives each side one obvious next step instead of a back-and-forth
// confirmation chain:
// - Seller: Accept (reserves stock and opens the buyer's Pay button), or
//   Decline with a plain reason; then Start preparing, then Dispatch.
// - Buyer: waiting note while the request is unanswered; once accepted,
//   Pay with the chosen independent escrow provider on its official site
//   (or pay the store directly), then confirm receipt when it arrives.
// BROKA never takes, holds or verifies money here; payment happens on the
// provider's own site (or directly with the store).

import Link from 'next/link'
import { useEffect, useState } from 'react'

import { REQUIRED_NOTICE, type EscrowProvider, readDirectory } from '@/lib/escrow-providers'
import { formatMinor, type Order } from '@/lib/orders'

import { Icon } from './Icon'
import styles from './messaging.module.css'

const REASONS: Array<{ code: string; label: string }> = [
  { code: 'out_of_stock', label: 'Out of stock' },
  { code: 'delivery_unavailable', label: "Can't deliver there" },
  { code: 'other', label: 'Another reason' },
]

export type OrderCardAction = (action: string, body?: Record<string, unknown>) => Promise<void>

/** Module-level cache so several cards in one thread share one directory read. */
let providersPromise: Promise<EscrowProvider[]> | null = null

function loadProviders(): Promise<EscrowProvider[]> {
  if (!providersPromise) {
    providersPromise = fetch('/api/stores/escrow-providers')
      .then((r) => (r.ok ? r.json() : null))
      .then((data) => readDirectory(data)?.providers ?? [])
      .catch(() => {
        providersPromise = null
        return []
      })
  }
  return providersPromise
}

function holdLabel(iso: string | null | undefined): string {
  if (!iso) return ''
  const mins = Math.max(0, Math.ceil((new Date(iso).getTime() - Date.now()) / 60_000))
  if (mins <= 1) return 'under 1 min left'
  if (mins < 60) return `${mins} min left`
  const h = Math.floor(mins / 60)
  return `${h}h ${mins % 60}m left`
}

export function OrderRequestCard({
  card,
  fallbackText,
  onAction,
  orderHref,
  highlighted = false,
  providers: givenProviders,
}: {
  card?: Order
  fallbackText: string
  onAction: OrderCardAction
  orderHref?: string
  highlighted?: boolean
  providers?: EscrowProvider[]
}) {
  const [busy, setBusy] = useState(false)
  const [error, setError] = useState<string | null>(null)
  const [feeOpen, setFeeOpen] = useState(false)
  const [feeText, setFeeText] = useState('')
  const [declining, setDeclining] = useState(false)
  const [note, setNote] = useState('')
  const [pickedProvider, setPickedProvider] = useState('')
  const [pickedArrangement, setPickedArrangement] = useState<'independent_escrow' | 'direct_to_seller'>(
    card?.payment.arrangement === 'direct_to_seller' ? 'direct_to_seller' : 'independent_escrow',
  )
  const [fetchedProviders, setFetchedProviders] = useState<EscrowProvider[]>([])

  const canChooseBuyer = Boolean(card && card.role === 'buyer' && card.payment.can_choose)
  useEffect(() => {
    if (!canChooseBuyer || givenProviders) return
    let live = true
    void loadProviders().then((list) => {
      if (live) setFetchedProviders(list)
    })
    return () => {
      live = false
    }
  }, [canChooseBuyer, givenProviders])

  if (!card) {
    return (
      <div className={styles.orderCard} data-testid="order-request-card" aria-busy="true">
        <p className={styles.orderCardFallback}>{fallbackText}</p>
        <p className={styles.orderCardHint}>Loading live order details…</p>
      </div>
    )
  }

  const providers = givenProviders ?? (fetchedProviders.length ? fetchedProviders : undefined)
  const actions = new Set(card.allowed_actions)
  const provider = card.payment.provider
  const list = providers ?? []
  const defaultPid = list.some((p) => p.id === 'kenyaescrow') ? 'kenyaescrow' : (list[0]?.id ?? '')
  const effectivePid = pickedProvider || defaultPid

  const run = async (action: string, body?: Record<string, unknown>) => {
    if (busy) return
    setBusy(true)
    setError(null)
    try {
      await onAction(action, body)
      setDeclining(false)
      setFeeOpen(false)
    } catch (e) {
      setError(e instanceof Error && e.message ? e.message : "Couldn't update the order just now. Try again.")
    } finally {
      setBusy(false)
    }
  }

  const accept = () => {
    const parsed = feeOpen && feeText.trim() ? Number(feeText) : NaN
    const feeMinor = Number.isFinite(parsed) && parsed > 0 ? Math.round(parsed * 100) : undefined
    void run('accept', { confirm_immediately: true, ...(feeMinor !== undefined ? { delivery_fee_minor: feeMinor } : {}) })
  }

  const stage = card.expiry_stage === 'buyer_payment' && card.status === 'confirmed' ? 'buyer_payment' : card.expiry_stage
  const totalLabel = formatMinor(card.totals.display_total_minor, card.currency)

  return (
    <div
      className={`${styles.orderCard} ${highlighted ? styles.orderCardHighlighted : ''}`}
      data-testid="order-request-card"
      data-status={card.status}
    >
      <div className={styles.orderCardHead}>
        <span className={styles.orderCardTitle}>
          <Icon name="receipt" size={15} aria-hidden="true" />
          <strong>Order {card.reference}</strong>
        </span>
        <span className={styles.orderCardStatus} data-status={card.status}>
          {card.status_label}
        </span>
      </div>

      <ul className={styles.orderCardItems}>
        {card.items.map((i) => (
          <li key={i.id}>
            <span>
              {i.quantity} × {i.name}
            </span>
            {formatMinor(i.line_total_minor, card.currency) && <span>{formatMinor(i.line_total_minor, card.currency)}</span>}
          </li>
        ))}
      </ul>

      <dl className={styles.orderCardFacts}>
        <div>
          <dt>{card.fulfilment.method === 'collection' ? 'Collection' : 'Delivery'}</dt>
          <dd>
            {card.fulfilment.method === 'delivery'
              ? card.fulfilment.address || 'Delivery address on order'
              : `Collect from ${card.store.name ?? 'the store'}`}
          </dd>
        </div>
        {totalLabel && (
          <div>
            <dt>{card.totals.final ? 'Total' : 'Estimated'}</dt>
            <dd>{totalLabel}</dd>
          </div>
        )}
        <div>
          <dt>Payment</dt>
          <dd>
            {provider
              ? `Escrow via ${provider.name ?? 'provider'}`
              : card.payment.arrangement === 'direct_to_seller'
                ? 'Pay the store directly'
                : 'Escrow (recommended)'}
          </dd>
        </div>
      </dl>

      {card.decline_reason && (
        <p className={styles.orderCardNotice}>
          Reason given: {card.decline_reason} {card.role === 'buyer' && 'You can reply below to agree another option.'}
        </p>
      )}
      {card.seller_note && <p className={styles.orderCardNotice}>Store note: {card.seller_note}</p>}

      {stage === 'buyer_payment' && card.expires_at && (
        <p className={styles.orderCardHold} data-testid="order-hold-countdown">
          <Icon name="clock" size={14} aria-hidden="true" /> Stock held · {holdLabel(card.expires_at)} to pay
        </p>
      )}

      {/* ── Seller controls ── */}
      {card.role === 'seller' && actions.has('accept') && (
        <div className={styles.orderCardActions}>
          <label className={styles.orderCardCheck}>
            <input type="checkbox" checked={feeOpen} onChange={(e) => setFeeOpen(e.target.checked)} disabled={busy} />
            <span>Add a delivery fee</span>
          </label>
          {feeOpen && (
            <label className={styles.orderCardFee}>
              <span className="visually-hidden">Delivery fee (KSh)</span>
              <input
                type="number"
                inputMode="decimal"
                min="0"
                step="1"
                placeholder="Fee in KSh"
                aria-label="Delivery fee (KSh)"
                value={feeText}
                onChange={(e) => setFeeText(e.target.value)}
                disabled={busy}
              />
            </label>
          )}
          <div className={styles.orderCardButtons}>
            <button type="button" className={styles.orderCardPrimary} onClick={accept} disabled={busy}>
              {busy ? 'Working…' : 'Accept'}
            </button>
            <button
              type="button"
              className={styles.orderCardSecondary}
              onClick={() => setDeclining((v) => !v)}
              disabled={busy}
            >
              Decline
            </button>
          </div>
          {declining && (
            <div className={styles.orderCardDecline}>
              <input
                type="text"
                maxLength={300}
                placeholder="Optional note to the customer"
                aria-label="Decline note (optional)"
                value={note}
                onChange={(e) => setNote(e.target.value)}
                disabled={busy}
              />
              <div className={styles.orderCardChips}>
                {REASONS.map((r) => (
                  <button
                    key={r.code}
                    type="button"
                    onClick={() =>
                      void run('decline', {
                        reason_code: r.code,
                        ...(note.trim() ? { reason: note.trim() } : {}),
                      })
                    }
                    disabled={busy}
                  >
                    {r.label}
                  </button>
                ))}
              </div>
            </div>
          )}
        </div>
      )}

      {card.role === 'seller' && !actions.has('accept') && (
        <div className={styles.orderCardButtons}>
          {actions.has('start_preparing') && (
            <button type="button" className={styles.orderCardPrimary} onClick={() => void run('start_preparing', {})} disabled={busy}>
              Start preparing
            </button>
          )}
          {actions.has('mark_ready') && (
            <button type="button" className={styles.orderCardSecondary} onClick={() => void run('mark_ready', {})} disabled={busy}>
              Ready for collection
            </button>
          )}
          {actions.has('dispatch') && (
            <button type="button" className={styles.orderCardPrimary} onClick={() => void run('dispatch', {})} disabled={busy}>
              Mark dispatched
            </button>
          )}
          {actions.has('mark_delivered') && (
            <button type="button" className={styles.orderCardPrimary} onClick={() => void run('mark_delivered', {})} disabled={busy}>
              Report delivered
            </button>
          )}
        </div>
      )}

      {/* ── Buyer controls ── */}
      {card.role === 'buyer' && card.status === 'submitted' && (
        <p className={styles.orderCardHint}>Waiting for the store to reply. Your stock is reserved once they accept.</p>
      )}

      {card.role === 'buyer' && (card.status === 'awaiting_buyer_confirmation' || card.status === 'seller_proposed_changes') && (
        <div className={styles.orderCardButtons}>
          {actions.has('confirm') && (
            <button type="button" className={styles.orderCardPrimary} onClick={() => void run('confirm', { revision: card.revision })} disabled={busy}>
              Confirm details
            </button>
          )}
        </div>
      )}

      {card.role === 'buyer' && card.status === 'confirmed' && (
        <div className={styles.orderCardPay}>
          {canChooseBuyer && (
            <div className={styles.orderCardChoose}>
              <label>
                <span className="visually-hidden">Payment method</span>
                <select
                  aria-label="Payment method"
                  value={pickedArrangement}
                  onChange={(e) => setPickedArrangement(e.target.value === 'direct_to_seller' ? 'direct_to_seller' : 'independent_escrow')}
                  disabled={busy}
                >
                  <option value="independent_escrow">Escrow (recommended)</option>
                  <option value="direct_to_seller">Pay the store directly</option>
                </select>
              </label>
              {pickedArrangement === 'independent_escrow' && list.length > 0 && (
                <label>
                  <span className="visually-hidden">Escrow provider</span>
                  <select aria-label="Escrow provider" value={effectivePid} onChange={(e) => setPickedProvider(e.target.value)} disabled={busy}>
                    {list.map((p) => (
                      <option key={p.id} value={p.id}>
                        {p.name} ({p.domain})
                      </option>
                    ))}
                  </select>
                </label>
              )}
              {(pickedArrangement !== card.payment.arrangement ||
                (pickedArrangement === 'independent_escrow' && effectivePid && effectivePid !== provider?.id)) && (
                <button
                  type="button"
                  className={styles.orderCardSecondary}
                  onClick={() =>
                    void run('payment-arrangement', {
                      arrangement: pickedArrangement,
                      ...(pickedArrangement === 'independent_escrow' && effectivePid ? { provider_id: effectivePid } : {}),
                    })
                  }
                  disabled={busy}
                >
                  Save payment choice
                </button>
              )}
            </div>
          )}

          {provider?.url && provider.url.startsWith('https://') ? (
            <>
              <a href={provider.url} target="_blank" rel="noopener noreferrer" className={styles.orderCardPayLink}>
                Pay with {provider.name ?? 'provider'} <Icon name="arrow" size={14} aria-hidden="true" />
              </a>
              <p className={styles.orderCardHint}>
                Opens {provider.domain} — check the address bar shows <strong>{provider.domain}</strong> before paying.
              </p>
            </>
          ) : card.payment.arrangement === 'direct_to_seller' || (canChooseBuyer && pickedArrangement === 'direct_to_seller') ? (
            <p className={styles.orderCardHint}>Pay {card.store.name ?? 'the store'} directly using the details agreed here in chat.</p>
          ) : (
            <p className={styles.orderCardHint}>Choose your escrow provider above to get its payment link.</p>
          )}

          <div className={styles.orderCardButtons}>
            {card.payment.allowed_reports.includes('buyer_reported_escrow_initiated') && (
              <button
                type="button"
                className={styles.orderCardSecondary}
                onClick={() => void run('payment-reports', { kind: 'buyer_reported_escrow_initiated' })}
                disabled={busy}
              >
                I&apos;ve started escrow
              </button>
            )}
            {card.payment.allowed_reports.includes('buyer_reported_payment_sent') && (
              <button
                type="button"
                className={styles.orderCardSecondary}
                onClick={() => void run('payment-reports', { kind: 'buyer_reported_payment_sent' })}
                disabled={busy}
              >
                I&apos;ve paid the store
              </button>
            )}
          </div>
          <p className={styles.orderCardTiny}>{provider ? REQUIRED_NOTICE : card.payment.notice}</p>
        </div>
      )}

      {card.role === 'buyer' && actions.has('confirm_received') && (
        <div className={styles.orderCardButtons}>
          <button type="button" className={styles.orderCardPrimary} onClick={() => void run('confirm_received', {})} disabled={busy}>
            Confirm received
          </button>
        </div>
      )}

      {card.role === 'buyer' && actions.has('cancel') && card.status !== 'completed' && (
        <button type="button" className={styles.orderCardLinkButton} onClick={() => void run('cancel', {})} disabled={busy}>
          Cancel request
        </button>
      )}

      {error && (
        <p className={styles.orderCardError} role="alert">
          {error}
        </p>
      )}

      {orderHref && (
        <Link href={orderHref} className={styles.orderCardDetails}>
          Full order details <Icon name="chevron" size={13} aria-hidden="true" />
        </Link>
      )}
    </div>
  )
}
