// The store's owner has a customer's conversation on screen: read up to the
// newest of the customer's messages it shows (POST {store, buyer, product?,
// up_to_message_id}) - the unanswered badge counts down from it, and the
// customer sees "Seen", which is true.
import type { NextRequest } from 'next/server'

import { callApi, crossSite, readJson, respond, safeId } from '@/lib/session'

export async function POST(req: NextRequest) {
  const refused = crossSite(req)
  if (refused) return refused
  const body = (await readJson(req)) ?? {}
  const store = safeId(body.store)
  const buyer = safeId(body.buyer)
  const product = body.product ? safeId(body.product) : null
  const upTo = safeId(body.up_to_message_id)
  if (!store || !buyer || (body.product && !product) || !upTo) {
    return respond({ status: 400, data: { detail: { code: 'INVALID', message: 'Nothing to mark read.' } }, cookies: [] })
  }
  const path = product ? `/negotiate/${product}/mark-read` : `/negotiate/store/${store}/mark-read`
  return respond(await callApi(req, path, { method: 'POST', body: { buyer_id: buyer, up_to_message_id: upTo } }), () => ({ read: true }))
}
