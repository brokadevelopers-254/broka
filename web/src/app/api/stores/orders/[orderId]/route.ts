// One of the signed-in buyer's orders (GET). The API answers 404 for an
// order that isn't theirs; so does this.
import type { NextRequest } from 'next/server'

import { callApi, respond, safeId } from '@/lib/session'

export const dynamic = 'force-dynamic'

export async function GET(req: NextRequest, { params }: { params: Promise<{ orderId: string }> }) {
  const id = safeId((await params).orderId)
  if (!id) return respond({ status: 404, data: { detail: { code: 'ORDER_NOT_FOUND', message: 'Order not found' } }, cookies: [] })
  const result = await callApi(req, `/orders/${id}`)
  // Reading the order is reading its updates - when the person is looking
  // (?seen=1: they opened the page, came back to it or acted; lib/order-reads.ts).
  // The page's own refresh every 30 seconds is not: a read update cancels the
  // text about it, and a buyer who left the page open after checking out was
  // never texted the store's answer. Best-effort: the order shows whether or
  // not this lands. Skipped when the session was just renewed - this
  // request's cookies are the old ones - and done on the next look.
  const seen = req.nextUrl.searchParams.get('seen') === '1'
  if (seen && result.status === 200 && result.cookies.length === 0) {
    await callApi(req, '/orders/notifications/read', { method: 'POST', body: { order_id: id } })
  }
  return respond(result)
}
