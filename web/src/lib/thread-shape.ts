// A conversation's history as the website shows it - to the buyer on a
// store's page, and to the store in its workspace: only the direct
// conversation. No private notes from Zeno, no message to Zeno, no call
// card, no unsent message, and media as a mention (the app shows photos and
// voice notes), never a media address. The viewer's own messages keep the
// id their browser sent them with, so a page can tell the stored copy of a
// message it is still showing as "Sending…" from a second one.
import type { OrderStep, Side, ThreadMessage } from './messages'
import type { Order } from './orders'

const CLIENT_ID = /^[A-Za-z0-9_-]{8,64}$/

export function threadFrom(data: unknown, me: Side): { messages: ThreadMessage[] } {
  const rows = Array.isArray(data) ? data : []
  const messages: ThreadMessage[] = []
  for (const raw of rows) {
    const m = (raw ?? {}) as Record<string, unknown>
    const role = m.role
    if (m.via_ai === true || (role !== 'buyer' && role !== 'seller')) continue
    const kind = typeof m.msg_type === 'string' ? m.msg_type : 'text'
    if (kind === 'deleted' || kind === 'call') continue
    messages.push({
      id: typeof m.id === 'string' ? m.id : null,
      role,
      content: kind === 'text' || kind === 'order_request' ? String(m.content ?? '') : '',
      kind,
      ...(kind === 'order_request' && typeof m.store_order_id === 'string' && m.store_order_id
        ? { store_order_id: m.store_order_id }
        : {}),
      created_at: typeof m.created_at === 'string' ? m.created_at : null,
      ...(role === me && typeof m.client_msg_id === 'string' && CLIENT_ID.test(m.client_msg_id)
        ? { client_msg_id: m.client_msg_id }
        : {}),
      ...(typeof m.read_at === 'string' ? { read_at: m.read_at } : {}),
      ...(typeof m.is_read === 'boolean' ? { is_read: m.is_read } : {}),
    })
  }
  return { messages }
}

export const isClientId = (value: unknown): value is string => typeof value === 'string' && CLIENT_ID.test(value)

/** The buyer's orders with the store, step by step (GET /orders/timeline),
 *  as a conversation shows them: labels, references and times only. */
export function stepsFrom(data: unknown): OrderStep[] {
  const items = (data as { items?: unknown } | null)?.items
  if (!Array.isArray(items)) return []
  const steps: OrderStep[] = []
  for (const raw of items) {
    const s = (raw ?? {}) as Record<string, unknown>
    if (typeof s.id !== 'string' || typeof s.order_id !== 'string' || typeof s.label !== 'string') continue
    steps.push({
      id: s.id,
      order_id: s.order_id,
      reference: typeof s.reference === 'string' ? s.reference : '',
      kind: typeof s.kind === 'string' ? s.kind : '',
      label: s.label,
      created_at: typeof s.created_at === 'string' ? s.created_at : null,
    })
  }
  return steps
}

/** Live order cards for the order_request bubbles in a thread (GET /orders/timeline cards).
 *  Only entries that are shaped like an order view are passed on; the card itself
 *  still renders from allowed_actions, never from anything the browser invents. */
export function cardsFrom(data: unknown): Record<string, Order> {
  if (!data || typeof data !== 'object' || Array.isArray(data)) return {}
  const out: Record<string, Order> = {}
  for (const [key, raw] of Object.entries(data as Record<string, unknown>)) {
    const c = raw as Partial<Order> | null
    if (
      c &&
      typeof c === 'object' &&
      typeof c.id === 'string' &&
      c.id === key &&
      typeof c.status === 'string' &&
      Array.isArray(c.items) &&
      Array.isArray(c.allowed_actions)
    ) {
      out[key] = c as Order
    }
  }
  return out
}
