// The store answers a customer from the website (POST {store, buyer,
// product?, content, client_msg_id, me}) - through the chat engine the app
// uses (negotiate.direct_message): the same checks (the store's owner only,
// and only a customer who wrote to the store first), the same contact-leak
// scan, the same pushes, and the buyer's reply timer starts there.
//
// `me` is the page's own account id (from /api/stores/session). It decides
// nothing: the API refuses a sender that isn't the signed-in account.
import type { NextRequest } from 'next/server'

import { callApi, crossSite, readJson, respond, safeId } from '@/lib/session'
import { isClientId } from '@/lib/thread-shape'

export async function POST(req: NextRequest) {
  const refused = crossSite(req)
  if (refused) return refused
  const body = await readJson(req)
  const store = safeId(body?.store)
  const buyer = safeId(body?.buyer)
  const me = safeId(body?.me)
  const product = body?.product ? safeId(body.product) : null
  const content = typeof body?.content === 'string' ? body.content.slice(0, 2000) : ''
  if (!store || !buyer || !me || (body?.product && !product) || content.trim().length < 1) {
    return respond({ status: 400, data: { detail: { code: 'INVALID', message: 'Write your reply first.' } }, cookies: [] })
  }
  return respond(await callApi(req, '/negotiate/direct-message', {
    method: 'POST',
    body: {
      ...(product ? { listing_id: product } : { store_id: store }),
      sender_role: 'seller',
      sender_id: me,
      buyer_id: buyer,
      content,
      client_msg_id: isClientId(body?.client_msg_id) ? body.client_msg_id : undefined,
    },
  }))
}
