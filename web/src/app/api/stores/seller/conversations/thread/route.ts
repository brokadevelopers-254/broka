// One of the store's conversations, as its owner reads it on the website
// (GET ?store=&buyer=&product=): the same thread the app shows the store,
// cut to the direct conversation (lib/thread-shape.ts). The API decides
// whether the caller is the store's owner.
import type { NextRequest } from 'next/server'

import { callApi, respond, safeId } from '@/lib/session'
import { threadFrom } from '@/lib/thread-shape'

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
  const path = product ? `/negotiate/${product}/history?${q}` : `/negotiate/store/${store}/history?${q}`
  return respond(await callApi(req, path), (data) => threadFrom(data, 'seller'))
}
