// A store's action on one of its orders (POST), from the website. Only the
// store's own actions are passed on, each with only the fields it takes; the
// API decides whether this caller is the order's store and whether the order
// allows it now (allowed_actions). Nothing here can set a status, a buyer or
// a payment - a payment line is what the store SAYS it received.
import type { NextRequest } from 'next/server'

import { callApi, crossSite, readJson, respond, safeId } from '@/lib/session'

type Shape = (body: Record<string, unknown>) => Record<string, unknown>

const text = (value: unknown, max: number) => (typeof value === 'string' ? value.slice(0, max) : undefined)
const minor = (value: unknown) =>
  typeof value === 'number' && Number.isInteger(value) && value >= 0 && value <= 10_000_000_000 ? value : undefined

const ACTIONS: Record<string, { path: string; shape: Shape }> = {
  accept: {
    path: 'accept',
    shape: (b) => ({
      delivery_fee_minor: minor(b.delivery_fee_minor),
      seller_note: text(b.seller_note, 500),
      fulfilment_note: text(b.fulfilment_note, 300),
      confirm_immediately: b.confirm_immediately === true ? true : undefined,
    }),
  },
  propose: {
    path: 'propose',
    shape: (b) => ({
      items: (Array.isArray(b.items) ? b.items : []).slice(0, 20).map((raw) => {
        const i = (raw ?? {}) as Record<string, unknown>
        return {
          item_id: safeId(i.item_id) ?? '',
          quantity: Number.isInteger(i.quantity) ? i.quantity : -1,
          unit_price_minor: minor(i.unit_price_minor) || undefined,
        }
      }),
      fulfilment: b.fulfilment === 'delivery' || b.fulfilment === 'collection' ? b.fulfilment : undefined,
      delivery_fee_minor: minor(b.delivery_fee_minor),
      seller_note: text(b.seller_note, 500),
      fulfilment_note: text(b.fulfilment_note, 300),
    }),
  },
  decline: {
    path: 'decline',
    shape: (b) => ({
      reason: text(b.reason, 300),
      reason_code:
        b.reason_code === 'out_of_stock' || b.reason_code === 'delivery_unavailable' || b.reason_code === 'other'
          ? b.reason_code
          : undefined,
    }),
  },
  cancel: { path: 'cancel', shape: (b) => ({ reason: text(b.reason, 300) }) },
  preparing: { path: 'preparing', shape: () => ({}) },
  ready: { path: 'ready', shape: (b) => ({ fulfilment_note: text(b.fulfilment_note, 300) }) },
  dispatch: { path: 'dispatch', shape: (b) => ({ dispatch_note: text(b.dispatch_note, 300) }) },
  // The store reports it handed the order over. Only the buyer completes it.
  delivered: { path: 'delivered', shape: () => ({}) },
  'payment-reports': {
    path: 'payment-reports',
    shape: (b) => ({
      // Only the store's own report kinds: a store can't report the buyer's.
      kind: b.kind === 'seller_confirmed_receipt' || b.kind === 'seller_reported_escrow_release' ? b.kind : undefined,
      reference: text(b.reference, 64) || undefined,
      note: text(b.note, 300) || undefined,
    }),
  },
  // Seller approves one escrow payment-deadline extension. Body takes nothing.
  'payment-extension': { path: 'payment-extension', shape: () => ({}) },
}

export async function POST(req: NextRequest, { params }: { params: Promise<{ orderId: string; action: string }> }) {
  const refused = crossSite(req)
  if (refused) return refused
  const { orderId, action } = await params
  const id = safeId(orderId)
  const spec = Object.hasOwn(ACTIONS, action) ? ACTIONS[action] : undefined
  if (!id || !spec) {
    return respond({ status: 404, data: { detail: { code: 'NOT_FOUND', message: 'Not found' } }, cookies: [] })
  }
  const body = (await readJson(req)) ?? {}
  return respond(await callApi(req, `/orders/${id}/${spec.path}`, { method: 'POST', body: spec.shape(body) }))
}
