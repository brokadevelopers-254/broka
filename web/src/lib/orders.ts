// Store orders as the API returns them (backend api/domains/store_orders/),
// and the words the storefront puts beside them.
//
// BROKA records an order and what the buyer and the store SAY about paying;
// it never takes, holds or checks the money. So nothing here calls a
// payment "verified" or "secured": a payment record is labelled with who
// reported it (the labels come from the API), and the escrow providers are
// independent services the buyer opens on their own sites.

export type OrderStatus =
  | 'submitted'
  | 'seller_proposed_changes'
  | 'awaiting_buyer_confirmation'
  | 'confirmed'
  | 'preparing'
  | 'ready_for_pickup'
  | 'dispatched'
  | 'delivered'
  | 'completed'
  | 'declined'
  | 'cancelled'
  | 'expired'

export type Fulfilment = 'delivery' | 'collection'

export interface OrderImage {
  id: string
  thumb: string
  medium: string
  large: string
}

export interface OrderItem {
  id: string
  listing_id: string
  name: string
  price_unit: string | null
  image: OrderImage | null
  requested_quantity: number
  requested_unit_price_minor: number
  requested_line_total_minor: number
  proposed_quantity: number | null
  proposed_unit_price_minor: number | null
  final_quantity: number | null
  final_unit_price_minor: number | null
  quantity: number
  unit_price_minor: number
  line_total_minor: number
  changed: boolean
  removed: boolean
}

export interface PaymentReport {
  kind: string
  label: string
  actor_role: 'buyer' | 'seller'
  reference: string | null
  note: string | null
  created_at: string | null
  verified: false
}

export interface PaymentDeadline {
  state:
    | 'counting_down'
    | 'deadline_passed'
    | 'external_payment_pending'
    | 'escrow_release_reported'
    | 'not_started'
    | 'not_applicable'
  label: string
  deadline_at: string | null
  deadline_passed_at: string | null
  resolution_until: string | null
  active_target_at: string | null
  seconds_remaining: number | null
  /** Formatted by the backend (e.g. "23h 59m left") - web never computes a timer locally. */
  remaining_text: string | null
  in_resolution: boolean
  external_confirmation_pending: boolean
  escrow_initiated_reported_at: string | null
  extension_count: number
  max_extensions: number
  extensions_remaining: number
  extension_minutes: number
  extension_duration_label: string
  initial_window_minutes: number
  resolution_minutes: number
  resolution_duration_label: string
  initial_window_label: string
  extension_requested_at: string | null
}

export interface OrderPayment {
  arrangement: 'direct_to_seller' | 'independent_escrow' | null
  arrangement_label: string | null
  provider: {
    id: string
    name: string | null
    url: string | null
    domain: string | null
    independent: boolean
    notice: string
  } | null
  reports: PaymentReport[]
  summary: { label: string; awaiting_external_confirmation: boolean; status_note: string | null; verified: false }
  can_choose: boolean
  allowed_reports: string[]
  notice: string
  /** Present on newer backends; components must render it verbatim when present. */
  deadline?: PaymentDeadline | null
}

export interface OrderEvent {
  id: string
  kind: string
  label: string
  actor_role: 'buyer' | 'seller' | 'system'
  from_status: string | null
  to_status: string | null
  revision: number | null
  detail: Record<string, unknown> | null
  created_at: string | null
}

export interface Order {
  id: string
  reference: string
  role: 'buyer' | 'seller'
  status: OrderStatus
  status_label: string
  open: boolean
  store: { id: string; name: string | null; slug: string | null; url: string | null }
  currency: string
  items: OrderItem[]
  totals: {
    requested_subtotal_minor: number
    seller_subtotal_minor: number | null
    delivery_fee_minor: number | null
    total_minor: number | null
    display_total_minor: number
    final: boolean
  }
  fulfilment: {
    method: Fulfilment
    requested_method: Fulfilment
    address: string | null
    contact_phone: string | null
    note: string | null
    dispatch_note: string | null
  }
  buyer_note: string | null
  seller_note: string | null
  decline_reason: string | null
  decline_reason_code?: string | null
  cancel_reason: string | null
  cancelled_by: string | null
  problem: { note: string | null; reported_at: string | null } | null
  revision: number
  expires_at: string | null
  expires_in_seconds: number | null
  expiry_stage: 'seller_response' | 'buyer_confirmation' | null
  chat_url?: string | null
  allowed_actions: string[]
  payment: OrderPayment
  events: OrderEvent[]
  created_at: string | null
  updated_at: string | null
  replayed?: boolean
  /** The store's view only: who ordered (their name; contact is in `fulfilment`).
   *  `id` names the store's conversation with them. */
  buyer?: { id?: string; name: string | null; phone_verified: boolean }
}

export interface OrderSummary {
  id: string
  reference: string
  status: OrderStatus
  status_label: string
  open: boolean
  needs_action: boolean
  /** Whose move it is: the store's, the buyer's, or nobody's (on its way, or ended). */
  waiting_on?: 'seller' | 'buyer' | null
  item_count: number
  first_item: string | null
  /** The first few products, in order. */
  item_names?: string[]
  currency: string
  total_minor: number
  final: boolean
  fulfilment: Fulfilment
  created_at: string | null
  updated_at: string | null
  expires_at: string | null
  payment_deadline_state?: string | null
  payment_deadline_at?: string | null
  payment_deadline_label?: string | null
  store: { id: string; name: string | null; slug: string | null }
  /** The store's view only. */
  buyer_name?: string | null
  problem_reported?: boolean
}

const wholeShillings = new Intl.NumberFormat('en-KE', { maximumFractionDigits: 0 })
const withCents = new Intl.NumberFormat('en-KE', { minimumFractionDigits: 2, maximumFractionDigits: 2 })

/** "KES 12,500", or "KES 12,500.50" when there are cents. Amounts are
 *  integer cents from the API; the browser never computes a total. */
export function formatMinor(minor: number | null | undefined, currency = 'KES'): string {
  if (minor == null || !Number.isFinite(minor)) return ''
  const amount = minor / 100
  return `${currency} ${(Number.isInteger(amount) ? wholeShillings : withCents).format(amount)}`
}

/** "Thu 21 Nov, 14:05" in Kenya time, on a 24-hour clock like the opening hours. */
export function formatWhen(iso: string | null | undefined): string {
  if (!iso) return ''
  const date = new Date(iso)
  if (Number.isNaN(date.getTime())) return ''
  return date.toLocaleString('en-KE', {
    weekday: 'short',
    day: 'numeric',
    month: 'short',
    hour: '2-digit',
    minute: '2-digit',
    hourCycle: 'h23',
    timeZone: 'Africa/Nairobi',
  })
}

/** What a buyer-side button says, by action name. */
export const BUYER_ACTION_LABELS: Record<string, string> = {
  confirm: 'Confirm order',
  reject_proposal: 'Reject the changes',
  cancel: 'Cancel order',
  confirm_received: 'I received it',
  report_problem: 'Report a problem',
}

/** What the buyer's payment-report buttons say. Each one records what the
 *  buyer says they did - BROKA does not see the money. */
export const BUYER_REPORT_BUTTONS: Record<string, string> = {
  buyer_reported_payment_sent: 'Report that I paid the store',
  buyer_reported_escrow_initiated: 'Report that I started the escrow payment',
}

/** The statuses an order ends in without a sale. */
export const UNSUCCESSFUL: readonly OrderStatus[] = ['declined', 'cancelled', 'expired']

/** "Samsung A15, Charger and 3 more": what an order is for, from its summary. */
export function productsLine(o: Pick<OrderSummary, 'item_names' | 'first_item' | 'item_count'>): string {
  const names = (o.item_names?.length ? o.item_names : o.first_item ? [o.first_item] : []).filter(Boolean)
  if (!names.length) return o.item_count === 1 ? '1 product' : `${o.item_count} products`
  const more = o.item_count - names.length
  return more > 0 ? `${names.join(', ')} and ${more} more` : names.join(', ')
}

/** What a status means for the buyer, for its badge's colour: their move,
 *  under way, done, or ended without a sale. Only how it is drawn - the
 *  status, its words and what can be done next are the API's. */
export type OrderTone = 'action' | 'progress' | 'done' | 'ended'

export function orderTone(status: OrderStatus, waitingOnBuyer: boolean): OrderTone {
  if (status === 'completed') return 'done'
  if (UNSUCCESSFUL.includes(status)) return 'ended'
  return waitingOnBuyer ? 'action' : 'progress'
}

/** Short paths in the storefront for order pages (all under /store/, the
 *  only paths broka.co.ke passes to this site - lib/links.ts). */
export const ordersPath = '/store/orders'
export const orderPath = (id: string) => `/store/orders/${encodeURIComponent(id)}`

/** The store owner's own pages: "seller" is a reserved store link name
 *  (backend stores/naming.py), so no store can own these addresses. */
export const sellerPath = '/store/seller'
export const sellerOrderPath = (id: string) => `${sellerPath}/orders/${encodeURIComponent(id)}`
export const sellerMessagesPath = (conversation?: { storeId: string; buyerId: string; listingId?: string | null; orderId?: string | null }) => {
  if (!conversation) return `${sellerPath}/messages`
  const q = new URLSearchParams({ store: conversation.storeId, buyer: conversation.buyerId })
  if (conversation.listingId) q.set('product', conversation.listingId)
  if (conversation.orderId) q.set('order', conversation.orderId)
  return `${sellerPath}/messages?${q}`
}

/** What a store-side button says, by action name (allowed_actions). */
export const SELLER_ACTION_LABELS: Record<string, string> = {
  accept: 'Accept the order',
  propose: 'Propose changes',
  decline: 'Decline',
  start_preparing: 'Start preparing',
  mark_ready: 'Ready for collection',
  dispatch: 'Mark dispatched',
  mark_delivered: 'Report delivered',
  cancel: 'Cancel the order',
}

/** The store's payment-report buttons: what the store SAYS it received. */
export const SELLER_REPORT_BUTTONS: Record<string, string> = {
  seller_confirmed_receipt: 'I received the payment',
  seller_reported_escrow_release: 'The escrow service released the payment to me',
}
