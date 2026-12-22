// A signed-in buyer reports a store owner from the store details page.
// The API derives the store and owner on the server; this route only checks
// the browser's shape and forwards the session and idempotency key.
import { type NextRequest } from 'next/server'

import { callApi, crossSite, readJson, respond, safeId } from '@/lib/session'

export const dynamic = 'force-dynamic'

const CATEGORIES = new Set(['seller_conduct', 'safety', 'other'])

export async function POST(req: NextRequest, { params }: { params: Promise<{ id: string }> }) {
  const refused = crossSite(req)
  if (refused) return refused
  const storeId = safeId((await params).id)
  const body = await readJson(req)
  if (!storeId) {
    return respond({ status: 404, data: { detail: { code: 'NOT_FOUND', message: 'Store not found.' } }, cookies: [] })
  }
  if (!body) {
    return respond({ status: 400, data: { detail: { code: 'INVALID', message: 'Write what happened before sending the report.' } }, cookies: [] })
  }
  const category = typeof body.category === 'string' ? body.category : 'seller_conduct'
  const description = typeof body.description === 'string' ? body.description.trim() : ''
  if (!CATEGORIES.has(category)) {
    return respond({ status: 400, data: { detail: { code: 'INVALID', message: 'Choose a valid report reason.' } }, cookies: [] })
  }
  if (description.length < 10 || description.length > 5000) {
    return respond({ status: 400, data: { detail: { code: 'INVALID', message: 'Tell us what happened in 10 to 5,000 characters.' } }, cookies: [] })
  }
  return respond(await callApi(req, `/stores/${storeId}/reports`, {
    method: 'POST',
    body: { category, description },
    idempotencyKey: req.headers.get('x-idempotency-key'),
  }))
}
