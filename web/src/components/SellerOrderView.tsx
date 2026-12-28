'use client'

// One order, as the store answers it on the website - no app needed: who
// ordered and what, how it is handed over, what to do next, what the buyer
// and the store said about paying, and everything that happened. Every
// button is one the API says the order allows the store now
// (allowed_actions); the API decides again when it is pressed, and a
// change the buyer made meanwhile shows instead of being overwritten.
//
// The store reports; only the buyer completes. "Report delivered" says the
// store handed it over and asks the buyer to confirm they have it - it is
// never the buyer's receipt. Payment is the buyer's arrangement with the
// store: a payment line is what someone SAYS happened, never verified by
// BROKA, which takes no money.
import Link from 'next/link'
import { useRouter } from 'next/navigation'
import { useEffect, useState } from 'react'

import {
  formatMinor,
  formatWhen,
  type Fulfilment,
  type Order,
  type OrderItem,
  orderPath,
  SELLER_ACTION_LABELS,
  SELLER_REPORT_BUTTONS,
  sellerMessagesPath,
  sellerPath,
  UNSUCCESSFUL,
} from '@/lib/orders'
import { orderReadPath, useOrderReads } from '@/lib/order-reads'
import { parseShillings, shillingsText, type StoreThread, type StoreThreads } from '@/lib/seller'
import { refreshSession, useSession } from '@/lib/session-client'
import { webFetch } from '@/lib/web-api'
import { GUIDE_OPENERS, paidThrough } from '@/lib/zeno-guide'

import { Icon } from './Icon'
import { NotificationOptIn } from './NotificationOptIn'
import notifications from './notifications.module.css'
import { OrderStatusBadge } from './OrderStatusBadge'
import styles from './orders.module.css'
import { SignInPanel } from './SignInPanel'
import { ZenoGuide } from './ZenoGuide'

const POLL_MS = 30_000

/** What a form on this page is open for, by the API's action name. */
type Panel = 'accept' | 'propose' | 'decline' | 'cancel' | 'mark_ready' | 'dispatch' | 'mark_delivered' | null

/** The website's route for each action (app/api/stores/seller/orders/[orderId]/[action]). */
const ROUTE: Record<Exclude<Panel, null> | 'start_preparing', string> = {
  accept: 'accept',
  propose: 'propose',
  decline: 'decline',
  cancel: 'cancel',
  start_preparing: 'preparing',
  mark_ready: 'ready',
  dispatch: 'dispatch',
  mark_delivered: 'delivered',
}

interface Line {
  quantity: string
  price: string
}

function linesOf(order: Order): Record<string, Line> {
  return Object.fromEntries(
    order.items.map((i) => [i.id, { quantity: String(i.quantity), price: shillingsText(i.unit_price_minor) }]),
  )
}

function SellerItemRow({ item, currency }: { item: OrderItem; currency: string }) {
  const changed = item.quantity !== item.requested_quantity || item.unit_price_minor !== item.requested_unit_price_minor
  return (
    <li className={styles.item}>
      {item.image ? (
        // eslint-disable-next-line @next/next/no-img-element
        <img className={styles.thumb} src={item.image.thumb} alt="" loading="lazy" />
      ) : (
        <span className={styles.thumb} aria-hidden="true" />
      )}
      <div>
        <p className={styles.itemName}>{item.name}</p>
        {item.removed ? (
          <p className={`${styles.itemMeta} ${styles.changed}`}>You can&apos;t supply this one.</p>
        ) : (
          <p className={styles.itemMeta}>
            {item.quantity} × {formatMinor(item.unit_price_minor, currency)}
            {item.price_unit ? ` / ${item.price_unit}` : ''}
            {changed && (
              <span className={styles.was}>
                {' '}
                (asked for {item.requested_quantity} × {formatMinor(item.requested_unit_price_minor, currency)})
              </span>
            )}
          </p>
        )}
      </div>
      <strong>{formatMinor(item.line_total_minor, currency)}</strong>
    </li>
  )
}

function deadline(order: Order): string | null {
  const d = order.payment?.deadline
  if (d?.state === 'counting_down') return `${d.label}${d.remaining_text ? `: ${d.remaining_text}` : ''}.`
  if (d?.state === 'deadline_passed') return `${d.label} - stock stays reserved during the grace period.`
  if (d?.state === 'external_payment_pending') {
    return 'Buyer reported starting escrow - awaiting external confirmation (not verified by BROKA). Payment timer stopped.'
  }
  if (!order.expires_at) return null
  const when = formatWhen(order.expires_at)
  if (order.expiry_stage === 'seller_response') return `Reply by ${when}, or the request lapses.`
  if (order.expiry_stage === 'buyer_confirmation') {
    return `The buyer has until ${when} to confirm. After that your offer lapses and anything you set aside is released.`
  }
  return null
}

function eventDetail(e: Order['events'][number]): string | null {
  const d = e.detail ?? {}
  if (typeof d.reason === 'string') return d.reason
  if (typeof d.note === 'string') return d.note
  if (Array.isArray(d.changes) && d.changes.length) {
    return (d.changes as Array<Record<string, unknown>>)
      .map((c) => `${String(c.item)}: ${String(c.from_quantity)} → ${String(c.to_quantity)}`)
      .join(' · ')
  }
  if (typeof d.label === 'string') return `${d.label} (reported, not verified by BROKA)`
  return null
}

export function SellerOrderView({ orderId }: { orderId: string }) {
  const session = useSession()
  const router = useRouter()
  const [buyerPage, setBuyerPage] = useState<string | null>(null)
  const [order, setOrder] = useState<Order | null>(null)
  const [loadError, setLoadError] = useState<{ status: number; message: string } | null>(null)
  const [busy, setBusy] = useState(false)
  const [error, setError] = useState<string | null>(null)
  const [done, setDone] = useState<string | null>(null)
  const [panel, setPanel] = useState<Panel>(null)
  // While the order is open, the buyer's answer appears without a reload
  // (the poll); only what the store prompted marks its updates seen - the
  // texts about a cancelled order or a reported problem wait for that
  // (lib/order-reads.ts).
  const { reads, look, takeSeen } = useOrderReads(order?.open === true, POLL_MS)
  const [fee, setFee] = useState('')
  const [sellerNote, setSellerNote] = useState('')
  const [handoverNote, setHandoverNote] = useState('')
  const [reason, setReason] = useState('')
  const [lines, setLines] = useState<Record<string, Line>>({})
  const [method, setMethod] = useState<Fulfilment>('delivery')
  const [reference, setReference] = useState('')
  const [threads, setThreads] = useState<StoreThread[]>([])

  useEffect(() => {
    if (session.status !== 'signed_in') return
    let live = true
    const read = async () => {
      const r = await webFetch<Order>(orderReadPath(orderId, takeSeen()))
      if (!live) return
      if (r.ok) {
        // An order this account placed is the buyer's page, not the store's.
        if (r.data.role !== 'seller') {
          setBuyerPage(orderPath(r.data.id))
          return
        }
        setOrder(r.data)
        setLoadError(null)
      } else if (r.status === 401) void refreshSession()
      else setLoadError({ status: r.status, message: r.error.message })
    }
    void read()
    return () => {
      live = false
    }
  }, [session.status, orderId, reads, takeSeen])

  useEffect(() => {
    if (buyerPage) router.replace(buyerPage)
  }, [buyerPage, router])

  // The store's conversations with this buyer, to link the order to them.
  const storeId = order?.store.id ?? null
  const buyerId = order?.buyer?.id ?? null
  useEffect(() => {
    if (!storeId || !buyerId) return
    let live = true
    void webFetch<StoreThreads>(`/api/stores/seller/conversations?store=${encodeURIComponent(storeId)}`).then((r) => {
      if (live && r.ok) setThreads((r.data.items ?? []).filter((t) => t.buyer_id === buyerId))
    })
    return () => {
      live = false
    }
  }, [storeId, buyerId])

  if (session.status === 'loading') return <p className={styles.muted}>Loading the order…</p>
  if (session.status === 'signed_out') {
    return (
      <SignInPanel
        title="Sign in to answer this order"
        lead="Use the phone number your store is registered with. We'll text you a code - no app needed."
      />
    )
  }
  if (buyerPage) {
    return (
      <p className={styles.muted}>
        You placed this order. <Link href={buyerPage}>Opening it on your orders…</Link>
      </p>
    )
  }
  if (loadError) {
    return (
      <div className={styles.panel}>
        <p className={styles.error} role="alert">
          {loadError.status === 404 ? "We couldn't find that order in your store." : loadError.message}
        </p>
        <Link href={sellerPath} className={styles.linkish}>
          Your store&apos;s orders
        </Link>
      </div>
    )
  }
  if (!order) return <p className={styles.muted}>Loading the order…</p>

  const can = (a: string) => order.allowed_actions.includes(a)
  const currency = order.currency
  const buyerName = order.buyer?.name ?? 'The buyer'
  const delivery = method === 'delivery'
  // Public deal hints Zeno's guide may use on this order's own page (never the
  // buyer's name, phone, note or address): the items and the total, as the
  // buyer's OrderView sends them. The visual guide needs a deal to walk
  // through; this page has one.
  const sellerItemSummary = order.items
    .filter((i) => !i.removed)
    .map((i) => (i.quantity > 1 ? `${i.quantity} x ${i.name}` : i.name))
    .join(', ')
  const visualDeal = {
    role: 'seller' as const,
    ...(sellerItemSummary ? { itemDescription: sellerItemSummary } : {}),
    ...(Number.isFinite(order.totals.display_total_minor) && order.totals.display_total_minor > 0
      ? { agreedAmount: order.totals.display_total_minor / 100 }
      : {}),
    ...(order.currency ? { currency: order.currency } : {}),
  }

  const openPanel = (next: Exclude<Panel, null>) => {
    setError(null)
    setDone(null)
    setPanel(next)
    if (next === 'accept' || next === 'propose') {
      setFee(shillingsText(order.totals.delivery_fee_minor))
      setSellerNote(order.seller_note ?? '')
      setHandoverNote(order.fulfilment.note ?? '')
      setLines(linesOf(order))
      setMethod(order.fulfilment.method)
    } else {
      setReason('')
      setHandoverNote('')
    }
  }

  const act = async (action: keyof typeof ROUTE, body: Record<string, unknown> = {}, said?: string) => {
    if (busy) return
    setBusy(true)
    setError(null)
    setDone(null)
    const r = await webFetch<Order>(
      `/api/stores/seller/orders/${encodeURIComponent(order.id)}/${ROUTE[action]}`,
      { method: 'POST', body },
    )
    setBusy(false)
    if (r.ok) {
      setOrder(r.data)
      setPanel(null)
      setReference('')
      if (said) setDone(said)
    } else {
      setError(r.error.message)
      if (r.status === 401) void refreshSession()
      // The order may have moved on (the buyer cancelled, the request lapsed).
      look()
    }
  }

  // The delivery charge as typed: empty is "none stated", anything else must be an amount.
  const feeMinor = fee.trim() ? parseShillings(fee) : undefined
  const feeInvalid = fee.trim() !== '' && feeMinor === null

  const acceptBody = () => ({
    ...(order.fulfilment.requested_method === 'delivery' && feeMinor != null ? { delivery_fee_minor: feeMinor } : {}),
    seller_note: sellerNote.trim() || undefined,
    fulfilment_note: handoverNote.trim() || undefined,
  })

  const proposal = order.items.map((i) => {
    const line = lines[i.id] ?? { quantity: String(i.quantity), price: shillingsText(i.unit_price_minor) }
    const quantity = /^\d{1,4}$/.test(line.quantity.trim()) ? Number(line.quantity.trim()) : NaN
    const price = parseShillings(line.price)
    return { item: i, quantity, price }
  })
  const proposalInvalid =
    proposal.some((p) => !Number.isInteger(p.quantity) || p.price === null || p.price < 1) ||
    !proposal.some((p) => p.quantity > 0) ||
    (delivery && feeInvalid)
  const proposeBody = () => ({
    items: proposal.map((p) => ({ item_id: p.item.id, quantity: p.quantity, unit_price_minor: p.price })),
    fulfilment: method,
    ...(delivery && feeMinor != null ? { delivery_fee_minor: feeMinor } : {}),
    seller_note: sellerNote.trim() || undefined,
    fulfilment_note: handoverNote.trim() || undefined,
  })

  const sellerReports = order.payment.allowed_reports.filter((k) => k in SELLER_REPORT_BUTTONS)
  const ended = UNSUCCESSFUL.includes(order.status)
  const nextActions = ['accept', 'propose', 'decline', 'start_preparing', 'mark_ready', 'dispatch', 'mark_delivered', 'cancel']
  const anyAction = nextActions.some(can)
  const reasonOk = reason.trim().length >= 3

  return (
    <article className={styles.orderPage} data-testid="seller-order-view">
      <Link href={sellerPath} className={styles.backLink}>
        <Icon name="back" size={16} /> Your store&apos;s orders
      </Link>
      <header className={styles.orderHead}>
        <p className={styles.muted}>
          Order {order.reference} · {order.store.name} · from {buyerName}
        </p>
        <h1>{order.status_label}</h1>
        <OrderStatusBadge
          tone={can('accept') || can('start_preparing') || can('mark_ready') || can('dispatch') ? 'action' : ended ? 'ended' : order.status === 'completed' ? 'done' : 'progress'}
          testId="order-status"
        >
          {order.status.replace(/_/g, ' ')}
        </OrderStatusBadge>
        {deadline(order) && <p className={styles.notice}>{deadline(order)}</p>}
      </header>

      {order.problem && (
        <p className={styles.warning} role="status">
          {buyerName} reported a problem {formatWhen(order.problem.reported_at)}: {order.problem.note}
        </p>
      )}
      {order.buyer_note && (
        <p className={styles.notice}>
          <strong>From {buyerName}:</strong> {order.buyer_note}
        </p>
      )}
      {order.decline_reason && <p className={styles.error}>You declined it: {order.decline_reason}</p>}
      {order.cancel_reason && (
        <p className={styles.error}>
          Cancelled by {order.cancelled_by === 'seller' ? 'you' : buyerName}: {order.cancel_reason}
        </p>
      )}
      {order.status === 'delivered' && (
        <p className={styles.notice} role="status">
          You reported it handed over. {buyerName} completes the order by confirming they have it.
        </p>
      )}

      <section className={styles.panel} aria-labelledby="items-title">
        <h2 id="items-title" className={styles.panelTitle}>
          What {buyerName} ordered
        </h2>
        <ul className={styles.items}>
          {order.items.map((i) => (
            <SellerItemRow key={i.id} item={i} currency={currency} />
          ))}
        </ul>
        <dl className={styles.summaryRows}>
          <div>
            <dt>{order.totals.seller_subtotal_minor != null ? 'Your subtotal' : 'Subtotal at listed prices'}</dt>
            <dd>{formatMinor(order.totals.seller_subtotal_minor ?? order.totals.requested_subtotal_minor, currency)}</dd>
          </div>
          <div>
            <dt>Delivery</dt>
            <dd>
              {order.fulfilment.method === 'collection'
                ? 'Collected from you'
                : order.totals.delivery_fee_minor != null
                  ? formatMinor(order.totals.delivery_fee_minor, currency)
                  : order.totals.total_minor != null
                    ? 'No charge stated'
                    : 'You set it when you accept'}
            </dd>
          </div>
          <div className={styles.totalRow}>
            <dt>{order.totals.final ? 'Agreed total' : order.totals.total_minor != null ? 'Your total' : 'Estimated total'}</dt>
            <dd data-testid="order-total">{formatMinor(order.totals.display_total_minor, currency)}</dd>
          </div>
        </dl>
      </section>

      <section className={styles.panel} aria-labelledby="handover-title">
        <h2 id="handover-title" className={styles.panelTitle}>
          {order.fulfilment.method === 'delivery' ? 'Delivery' : 'Collection'}
        </h2>
        {order.fulfilment.method !== order.fulfilment.requested_method && (
          <p className={styles.changed}>
            {buyerName} asked for {order.fulfilment.requested_method}; you offered {order.fulfilment.method}.
          </p>
        )}
        {order.fulfilment.address && <p className={styles.muted}>Deliver to: {order.fulfilment.address}</p>}
        {order.fulfilment.contact_phone && (
          <p className={styles.muted}>
            Contact: <a href={`tel:${order.fulfilment.contact_phone.replace(/[^\d+]/g, '')}`}>{order.fulfilment.contact_phone}</a>
          </p>
        )}
        {order.fulfilment.note && <p className={styles.muted}>Your handover note: {order.fulfilment.note}</p>}
        {order.fulfilment.dispatch_note && <p className={styles.muted}>Dispatch: {order.fulfilment.dispatch_note}</p>}
        {order.buyer?.phone_verified === false && (
          <p className={styles.hint}>This buyer&apos;s phone number is not verified.</p>
        )}
      </section>

      {anyAction && (
        <section className={styles.panel} aria-labelledby="next-title" data-testid="seller-actions">
          <h2 id="next-title" className={styles.panelTitle}>
            What next
          </h2>

          {panel === 'accept' && can('accept') && (
            <div className={styles.field} role="group" aria-label="Accept the order">
              <p className={styles.notice}>
                {buyerName} is asked to confirm. Products you track stock for are set aside for them while they decide.
              </p>
              {order.fulfilment.requested_method === 'delivery' && (
                <>
                  <label htmlFor="accept-fee">Delivery charge in KES (leave empty if there is none)</label>
                  <input
                    id="accept-fee"
                    className={styles.input}
                    inputMode="decimal"
                    autoComplete="off"
                    value={fee}
                    onChange={(e) => setFee(e.target.value)}
                    aria-invalid={feeInvalid}
                  />
                  {feeInvalid && <p className={styles.error}>Write the charge as a number, like 250.</p>}
                </>
              )}
              <label htmlFor="accept-note">A note for {buyerName} (optional)</label>
              <textarea
                id="accept-note"
                className={styles.textarea}
                maxLength={500}
                value={sellerNote}
                onChange={(e) => setSellerNote(e.target.value)}
              />
              <label htmlFor="accept-handover">Handover details (optional) - when you deliver, or where to collect</label>
              <textarea
                id="accept-handover"
                className={styles.textarea}
                maxLength={300}
                value={handoverNote}
                onChange={(e) => setHandoverNote(e.target.value)}
              />
              <div className={styles.actions}>
                <button
                  type="button"
                  className={styles.primary}
                  disabled={busy || feeInvalid}
                  onClick={() => act('accept', acceptBody(), `Accepted. ${buyerName} is asked to confirm.`)}
                >
                  {busy ? 'Working…' : SELLER_ACTION_LABELS.accept}
                </button>
                <button type="button" className={styles.secondary} disabled={busy} onClick={() => setPanel(null)}>
                  Not now
                </button>
              </div>
            </div>
          )}

          {panel === 'propose' && can('propose') && (
            <div className={styles.field} role="group" aria-label="Propose changes">
              <p className={styles.notice}>
                Change what you can supply, a price or the handover. {buyerName} sees every change and nothing goes ahead
                unless they confirm it.
              </p>
              {order.items.map((i) => {
                const line = lines[i.id] ?? { quantity: String(i.quantity), price: shillingsText(i.unit_price_minor) }
                const set = (patch: Partial<Line>) => setLines((all) => ({ ...all, [i.id]: { ...line, ...patch } }))
                return (
                  <div key={i.id} className={notifications.lineEditor} data-testid="proposal-line">
                    <span>
                      {i.name}
                      <br />
                      <small className={styles.hint}>
                        Asked for {i.requested_quantity} × {formatMinor(i.requested_unit_price_minor, currency)}
                      </small>
                    </span>
                    <label>
                      <span className="visually-hidden">Quantity of {i.name} (0 if you can&apos;t supply it)</span>
                      <input
                        className={styles.input}
                        inputMode="numeric"
                        value={line.quantity}
                        onChange={(e) => set({ quantity: e.target.value })}
                      />
                    </label>
                    <label>
                      <span className="visually-hidden">Price each of {i.name}, KES</span>
                      <input
                        className={styles.input}
                        inputMode="decimal"
                        value={line.price}
                        onChange={(e) => set({ price: e.target.value })}
                      />
                    </label>
                  </div>
                )
              })}
              <p className={styles.hint}>Quantity 0: you can&apos;t supply that product. Prices are each, in KES.</p>
              <span className={styles.fieldLabel}>Handover</span>
              <div className={styles.choices}>
                <label className={`${styles.choice} ${method === 'delivery' ? styles.choiceActive : ''}`}>
                  <input
                    type="radio"
                    name="handover"
                    checked={method === 'delivery'}
                    disabled={!order.fulfilment.address}
                    onChange={() => setMethod('delivery')}
                  />
                  <span>
                    Delivery
                    {!order.fulfilment.address && (
                      <>
                        <br />
                        <small className={styles.hint}>No delivery address was given - agree it in chat first.</small>
                      </>
                    )}
                  </span>
                </label>
                <label className={`${styles.choice} ${method === 'collection' ? styles.choiceActive : ''}`}>
                  <input type="radio" name="handover" checked={method === 'collection'} onChange={() => setMethod('collection')} />
                  <span>Collection from you</span>
                </label>
              </div>
              {delivery && (
                <>
                  <label htmlFor="propose-fee">Delivery charge in KES (leave empty if there is none)</label>
                  <input
                    id="propose-fee"
                    className={styles.input}
                    inputMode="decimal"
                    autoComplete="off"
                    value={fee}
                    onChange={(e) => setFee(e.target.value)}
                    aria-invalid={feeInvalid}
                  />
                </>
              )}
              <label htmlFor="propose-note">Tell {buyerName} why (optional)</label>
              <textarea
                id="propose-note"
                className={styles.textarea}
                maxLength={500}
                value={sellerNote}
                onChange={(e) => setSellerNote(e.target.value)}
              />
              {proposalInvalid && (
                <p className={styles.hint} role="status">
                  Each line needs a whole number and a price, and at least one product must stay in the order.
                </p>
              )}
              <div className={styles.actions}>
                <button
                  type="button"
                  className={styles.primary}
                  disabled={busy || proposalInvalid}
                  onClick={() => act('propose', proposeBody(), `Sent. ${buyerName} is asked to review your changes.`)}
                >
                  {busy ? 'Working…' : 'Send the changes'}
                </button>
                <button type="button" className={styles.secondary} disabled={busy} onClick={() => setPanel(null)}>
                  Not now
                </button>
              </div>
            </div>
          )}

          {(panel === 'decline' || panel === 'cancel') && can(panel) && (
            <div className={styles.field} role="group" aria-label={panel === 'decline' ? 'Decline the order' : 'Cancel the order'}>
              <p className={styles.notice}>
                {panel === 'decline'
                  ? `The request ends and ${buyerName} is told why. Anything you set aside is released.`
                  : `The order ends and can't be reopened. Anything set aside is released, and ${buyerName} is told why.`}
              </p>
              <label htmlFor="reason">Why? {buyerName} sees this.</label>
              <textarea
                id="reason"
                className={styles.textarea}
                maxLength={300}
                value={reason}
                onChange={(e) => setReason(e.target.value)}
              />
              <div className={styles.actions}>
                <button
                  type="button"
                  className={styles.danger}
                  disabled={busy || !reasonOk}
                  onClick={() => act(panel, { reason: reason.trim() }, panel === 'decline' ? 'Declined.' : 'Cancelled.')}
                >
                  {busy ? 'Working…' : panel === 'decline' ? 'Yes, decline the order' : 'Yes, cancel the order'}
                </button>
                <button type="button" className={styles.secondary} disabled={busy} onClick={() => setPanel(null)}>
                  Not now
                </button>
              </div>
            </div>
          )}

          {(panel === 'mark_ready' || panel === 'dispatch') && can(panel) && (
            <div className={styles.field} role="group" aria-label={SELLER_ACTION_LABELS[panel]}>
              <label htmlFor="handover-note">
                {panel === 'mark_ready'
                  ? 'Collection details (optional) - where and when'
                  : 'Dispatch details (optional) - e.g. the courier and when to expect it'}
              </label>
              <textarea
                id="handover-note"
                className={styles.textarea}
                maxLength={300}
                value={handoverNote}
                onChange={(e) => setHandoverNote(e.target.value)}
              />
              <div className={styles.actions}>
                <button
                  type="button"
                  className={styles.primary}
                  disabled={busy}
                  onClick={() =>
                    panel === 'mark_ready'
                      ? act('mark_ready', { fulfilment_note: handoverNote.trim() || undefined }, `${buyerName} is told it's ready.`)
                      : act('dispatch', { dispatch_note: handoverNote.trim() || undefined }, `${buyerName} is told it's on its way.`)
                  }
                >
                  {busy ? 'Working…' : SELLER_ACTION_LABELS[panel]}
                </button>
                <button type="button" className={styles.secondary} disabled={busy} onClick={() => setPanel(null)}>
                  Not now
                </button>
              </div>
            </div>
          )}

          {panel === 'mark_delivered' && can('mark_delivered') && (
            <div className={styles.field} role="group" aria-label="Report delivered">
              <p className={styles.notice}>
                Report it only once {buyerName} has it. {buyerName} is asked to confirm they received it - only they can
                complete the order.
              </p>
              <div className={styles.actions}>
                <button
                  type="button"
                  className={styles.primary}
                  disabled={busy}
                  onClick={() => act('mark_delivered', {}, `Reported. ${buyerName} is asked to confirm they have it.`)}
                >
                  {busy ? 'Working…' : 'Yes, I handed it over'}
                </button>
                <button type="button" className={styles.secondary} disabled={busy} onClick={() => setPanel(null)}>
                  Not now
                </button>
              </div>
            </div>
          )}

          {!panel && (
            <div className={styles.actions}>
              {can('accept') && (
                <button type="button" className={styles.primary} onClick={() => openPanel('accept')}>
                  {SELLER_ACTION_LABELS.accept}
                </button>
              )}
              {can('start_preparing') && (
                <button
                  type="button"
                  className={styles.primary}
                  disabled={busy}
                  onClick={() => act('start_preparing', {}, 'Marked as being prepared.')}
                >
                  {SELLER_ACTION_LABELS.start_preparing}
                </button>
              )}
              {can('mark_ready') && (
                <button type="button" className={styles.primary} onClick={() => openPanel('mark_ready')}>
                  {SELLER_ACTION_LABELS.mark_ready}
                </button>
              )}
              {can('dispatch') && (
                <button type="button" className={styles.primary} onClick={() => openPanel('dispatch')}>
                  {SELLER_ACTION_LABELS.dispatch}
                </button>
              )}
              {can('mark_delivered') && (
                <button type="button" className={styles.secondary} onClick={() => openPanel('mark_delivered')}>
                  {SELLER_ACTION_LABELS.mark_delivered}
                </button>
              )}
              {can('propose') && (
                <button type="button" className={styles.secondary} onClick={() => openPanel('propose')}>
                  {SELLER_ACTION_LABELS.propose}
                </button>
              )}
              {can('decline') && (
                <button type="button" className={styles.danger} onClick={() => openPanel('decline')}>
                  {SELLER_ACTION_LABELS.decline}
                </button>
              )}
              {can('cancel') && (
                <button type="button" className={styles.danger} onClick={() => openPanel('cancel')}>
                  {SELLER_ACTION_LABELS.cancel}
                </button>
              )}
            </div>
          )}
        </section>
      )}
      {done && (
        <p className={styles.notice} role="status" data-testid="seller-done">
          {done}
        </p>
      )}
      {error && (
        <p className={styles.error} role="alert" data-testid="order-error">
          {error}
        </p>
      )}

      <NotificationOptIn context="store" />

      {order.buyer?.id && (
        <section className={styles.panel} aria-labelledby="conversation-title" data-testid="order-conversation">
          <h2 id="conversation-title" className={styles.panelTitle}>
            Conversations with {buyerName}
          </h2>
          <div className={styles.actions}>
            {/* The store's conversation with this buyer is the order's: its
                steps show there between the messages. An order is the buyer
                speaking to the store, so the store may write first. */}
            {!threads.some((t) => !t.listing_id) && (
              <Link
                href={sellerMessagesPath({ storeId: order.store.id, buyerId: order.buyer.id })}
                className={styles.actionLink}
              >
                <Icon name="chat" size={17} /> Message {buyerName}
              </Link>
            )}
            {threads.map((t) => (
              <Link
                key={t.key}
                href={sellerMessagesPath({ storeId: t.store_id, buyerId: t.buyer_id, listingId: t.listing_id })}
                className={styles.actionLink}
              >
                <Icon name="chat" size={17} /> {t.listing_name ? `About ${t.listing_name}` : `Message ${buyerName}`}
                {t.awaiting_reply ? ' · waiting for your reply' : ''}
              </Link>
            ))}
          </div>
        </section>
      )}

      {!ended && (
        <section className={styles.panel} aria-labelledby="payment-title" data-testid="payment">
          <h2 id="payment-title" className={styles.panelTitle}>
            Payment
          </h2>
          <p className={styles.notice}>{order.payment.notice}</p>
          {order.payment.arrangement && (
            <p>
              <strong>{order.payment.arrangement_label}</strong>
              {order.payment.provider?.name ? ` - ${order.payment.provider.name}` : ''}
            </p>
          )}
          {/* Paid through escrow: Zeno walks the store through being paid
              by that service - when to hand over, and what not to trust - as
              the app's "I'm selling - show me how to get paid" does. */}
          {order.payment.arrangement === 'independent_escrow' && (
            <ZenoGuide
              variant="inline"
              label={
                order.payment.provider?.name
                  ? `Zeno, show me how to get paid through ${order.payment.provider.name}`
                  : 'Zeno, show me how to get paid through escrow'
              }
              prompt={order.payment.provider?.name ? paidThrough(order.payment.provider.name) : GUIDE_OPENERS.selling}
              visualProviderId={order.payment.provider?.id}
              visualDeal={visualDeal}
            />
          )}
          <p data-testid="payment-summary">
            {order.payment.summary.label}
            {order.payment.summary.status_note ? ` · ${order.payment.summary.status_note}` : ''}
          </p>
          {order.payment.reports.length > 0 && (
            <ul className={styles.reportList}>
              {order.payment.reports.map((r) => (
                <li key={r.kind}>
                  <strong>{r.label}</strong>
                  <br />
                  <small className={styles.hint}>
                    Reported by {r.actor_role === 'seller' ? 'you' : buyerName} {formatWhen(r.created_at)} · not verified by
                    BROKA{r.reference ? ` · reference ${r.reference}` : ''}
                  </small>
                </li>
              ))}
            </ul>
          )}
          {sellerReports.length > 0 && (
            <div className={styles.field}>
              <label htmlFor="payment-reference">Payment reference (optional)</label>
              <input
                id="payment-reference"
                className={styles.input}
                maxLength={64}
                autoComplete="off"
                value={reference}
                onChange={(e) => setReference(e.target.value)}
                placeholder="e.g. an M-Pesa or escrow transaction code"
              />
              <div className={styles.actions}>
                {sellerReports.map((kind) => (
                  <button
                    key={kind}
                    type="button"
                    className={styles.secondary}
                    disabled={busy}
                    onClick={async () => {
                      if (busy) return
                      setBusy(true)
                      setError(null)
                      const r = await webFetch<Order>(
                        `/api/stores/seller/orders/${encodeURIComponent(order.id)}/payment-reports`,
                        { method: 'POST', body: { kind, reference: reference.trim() || undefined } },
                      )
                      setBusy(false)
                      if (r.ok) {
                        setOrder(r.data)
                        setReference('')
                      } else setError(r.error.message)
                    }}
                  >
                    {SELLER_REPORT_BUTTONS[kind]}
                  </button>
                ))}
              </div>
              <p className={styles.hint}>This records what you say happened. It is your report, not a confirmation from BROKA.</p>
            </div>
          )}
        </section>
      )}

      <section className={styles.panel} aria-labelledby="history-title">
        <h2 id="history-title" className={styles.panelTitle}>
          History
        </h2>
        <ol className={styles.timeline}>
          {order.events.map((e) => (
            <li key={e.id}>
              <strong>{e.label}</strong>
              {eventDetail(e) && <span className={styles.muted}>{eventDetail(e)}</span>}
              <time dateTime={e.created_at ?? undefined}>{formatWhen(e.created_at)}</time>
            </li>
          ))}
        </ol>
      </section>
      <p>
        <Link href={sellerPath} className={styles.linkish}>
          All your store&apos;s orders
        </Link>
      </p>
    </article>
  )
}
