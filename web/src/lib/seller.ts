// A store's own side of the website: its orders and its conversations with
// customers, as the API gives them to the store's owner (backend
// api/domains/store_orders/router.py: GET /stores/{id}/orders,
// GET /stores/{id}/conversations). The same orders and conversations the
// BROKA app shows the store; the API checks the caller owns the store.

/** The store's orders by what they are waiting for (backend lifecycle.SELLER_GROUPS). */
export type SellerGroup =
  | 'needs_action'
  | 'new'
  | 'awaiting_buyer'
  | 'to_fulfil'
  | 'ready_or_dispatched'
  | 'completed'
  | 'closed'
  | 'all'

export const SELLER_GROUPS: ReadonlyArray<{ key: SellerGroup; label: string; empty: string }> = [
  { key: 'needs_action', label: 'Needs you', empty: 'Nothing is waiting for you. New orders show here.' },
  { key: 'new', label: 'New', empty: 'No new orders just now.' },
  { key: 'awaiting_buyer', label: 'Waiting for the buyer', empty: 'No orders are waiting for a buyer.' },
  { key: 'to_fulfil', label: 'To prepare', empty: 'Nothing to prepare.' },
  { key: 'ready_or_dispatched', label: 'Ready or on its way', empty: 'Nothing ready or on its way.' },
  { key: 'completed', label: 'Completed', empty: 'No completed orders yet.' },
  { key: 'closed', label: 'Declined or cancelled', empty: 'None declined, cancelled or lapsed.' },
  { key: 'all', label: 'All', empty: 'No orders yet. When a customer orders from your store, it shows here.' },
]

export const isSellerGroup = (value: unknown): value is SellerGroup =>
  typeof value === 'string' && SELLER_GROUPS.some((g) => g.key === value)

/** One of the store's conversations with a customer, as its owner's list shows it. */
export interface StoreThread {
  /** listing:<id>:<buyer> or store:<id>:<buyer>. */
  key: string
  store_id: string
  listing_id: string | null
  listing_name: string | null
  buyer_id: string
  buyer_name: string
  /** The newest direct message: its words (a photo or voice note as a word), whose, when. */
  last: { role: 'buyer' | 'seller'; text: string; at: string | null }
  /** The customer's messages the store has not read. */
  unread: number
  /** The customer wrote last: they are waiting for the store. */
  awaiting_reply: boolean
}

export interface StoreThreads {
  items: StoreThread[]
  awaiting_reply: number
  unread: number
}

/** The thread's own address in the workspace, from its parts. */
export function threadKey(t: { listing_id: string | null; store_id: string; buyer_id: string }): string {
  return t.listing_id ? `listing:${t.listing_id}:${t.buyer_id}` : `store:${t.store_id}:${t.buyer_id}`
}

/** An amount in shillings typed by a person, as the API's integer cents:
 *  "350", "1,200", "99.50". Null for anything else - never a guess. */
export function parseShillings(text: string): number | null {
  const clean = text.replace(/[\s,]/g, '').replace(/^KES/i, '')
  if (!/^\d{1,9}(\.\d{1,2})?$/.test(clean)) return null
  const [whole, cents = ''] = clean.split('.')
  return Number(whole) * 100 + Number(cents.padEnd(2, '0'))
}

/** Cents as a person types them back: "350", "99.50". */
export function shillingsText(minor: number | null | undefined): string {
  if (minor == null || !Number.isFinite(minor)) return ''
  return minor % 100 === 0 ? String(minor / 100) : (minor / 100).toFixed(2)
}
