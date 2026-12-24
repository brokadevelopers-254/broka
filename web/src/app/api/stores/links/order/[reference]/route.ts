// Where a text's order link goes (GET /store/order/<reference> asks this):
// the signed-in account's own page for that order - the buyer's, or the
// store's. The reference opens nothing by itself; the API answers 404 to
// anyone who is not one of the order's two people, and so does this.
import type { NextRequest } from 'next/server'

import { orderPath, sellerOrderPath } from '@/lib/orders'
import { callApi, respond, safeId } from '@/lib/session'

export const dynamic = 'force-dynamic'

const REFERENCE = /^BK-[A-Za-z0-9]{8}$/

export async function GET(req: NextRequest, { params }: { params: Promise<{ reference: string }> }) {
  const reference = (await params).reference
  if (!REFERENCE.test(reference)) {
    return respond({ status: 404, data: { detail: { code: 'ORDER_NOT_FOUND', message: 'Order not found' } }, cookies: [] })
  }
  const result = await callApi(req, `/orders/lookup?reference=${encodeURIComponent(reference)}`)
  return respond(result, (data) => {
    const d = (data ?? {}) as Record<string, unknown>
    const id = safeId(d.id)
    if (!id) return { path: null }
    const chatUrl = typeof d.chat_url === 'string' && d.chat_url.startsWith('/store/') && !d.chat_url.startsWith('//') ? d.chat_url : null
    return { role: d.role, path: chatUrl ?? (d.role === 'seller' ? sellerOrderPath(id) : orderPath(id)) }
  })
}
