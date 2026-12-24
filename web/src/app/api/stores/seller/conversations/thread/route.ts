// One of the store's conversations, as its owner reads it on the website
// (GET ?store=&buyer=&product=): the same thread the app shows the store,
// cut to the direct conversation (lib/thread-shape.ts), with the customer's
// orders with the store step by step between the messages. The API decides
// whether the caller is the store's owner.
import type { NextRequest } from 'next/server'

import type { OrderStep } from '@/lib/messages'
import type { Order } from '@/lib/orders'
import { callApi, respond, safeId } from '@/lib/session'
import { cardsFrom, stepsFrom, threadFrom } from '@/lib/thread-shape'

export const dynamic = 'force-dynamic'

export async function GET(req: NextRequest) {
  const p = req.nextUrl.searchParams
  const store = safeId(p.get('store'))
  const buyer = safeId(p.get('buyer'))
  const product = p.get('product') ? safeId(p.get('product')) : null
  if (!store || !buyer || (p.get('product') && !product)) {
    return respond({ status: 404, data: { detail: { code: 'NOT_FOUND', message: 'Not found' } }, cookies: [] })
  }
  const q = new URLSearchParams({ buyer_id: buyer })
  if (product) {
    return respond(await callApi(req, `/negotiate/${product}/history?${q}`), (data) => threadFrom(data, 'seller'))
  }
  const history = await callApi(req, `/negotiate/store/${store}/history?${q}`)
  let steps: OrderStep[] = []
  let cards: Record<string, Order> = {}
  if (history.status === 200 && history.cookies.length === 0) {
    const timeline = await callApi(req, `/orders/timeline?${new URLSearchParams({ store_id: store, buyer_id: buyer, cards: 'true' })}`)
    if (timeline.status === 200) {
      steps = stepsFrom(timeline.data)
      cards = cardsFrom((timeline.data as { cards?: unknown } | null)?.cards)
    }
  }
  return respond(history, (data) => ({ ...threadFrom(data, 'seller'), steps, cards }))
}
