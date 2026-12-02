// Mark order updates read (POST {ids?: string[], order_id?, all?: true}) -
// only the caller's own: the API keys every update on its recipient.
import type { NextRequest } from 'next/server'

import { callApi, crossSite, readJson, respond, safeId } from '@/lib/session'

export async function POST(req: NextRequest) {
  const refused = crossSite(req)
  if (refused) return refused
  const body = (await readJson(req)) ?? {}
  const ids = Array.isArray(body.ids) ? body.ids.map(safeId).filter((v): v is string => Boolean(v)).slice(0, 100) : undefined
  const orderId = body.order_id ? safeId(body.order_id) : null
  return respond(await callApi(req, '/orders/notifications/read', {
    method: 'POST',
    body: { ids: ids?.length ? ids : undefined, order_id: orderId ?? undefined, all: body.all === true },
  }))
}
