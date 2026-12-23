// A signed-in buyer reviews a store from its details page or chat thread.
// Eligibility (a deal with this store or an answered conversation with it),
// duplicate protection and rate limits live on the API; this route checks
// the browser's shape and origin and forwards session and idempotency key.
import type { NextRequest } from 'next/server'

import { callApi, crossSite, readJson, respond, safeId } from '@/lib/session'

export const dynamic = 'force-dynamic'

export async function POST(req: NextRequest, { params }: { params: Promise<{ id: string }> }) {
  const refused = crossSite(req)
  if (refused) return refused
  const storeId = safeId((await params).id)
  if (!storeId) {
    return respond({ status: 404, data: { detail: { code: 'NOT_FOUND', message: 'Store not found.' } }, cookies: [] })
  }
  const body = await readJson(req)
  if (!body) {
    return respond({ status: 400, data: { detail: { code: 'INVALID', message: 'Write a star rating from 1 to 5.' } }, cookies: [] })
  }
  const { rating } = body
  if (typeof rating !== 'number' || !Number.isInteger(rating) || rating < 1 || rating > 5) {
    return respond({ status: 400, data: { detail: { code: 'INVALID', message: 'Choose a star rating from 1 to 5.' } }, cookies: [] })
  }
  const rawComment = body.comment
  if (rawComment != null && typeof rawComment !== 'string') {
    return respond({ status: 400, data: { detail: { code: 'INVALID', message: 'The review comment must be text.' } }, cookies: [] })
  }
  const comment = (typeof rawComment === 'string' ? rawComment : '').trim()
  if (comment.length > 1000) {
    return respond({
      status: 400,
      data: { detail: { code: 'INVALID', message: 'Keep your comment to 1,000 characters or fewer.' } },
      cookies: [],
    })
  }
  const result = await callApi(req, `/stores/${storeId}/reviews`, {
    method: 'POST',
    body: { rating, comment },
    idempotencyKey: req.headers.get('x-idempotency-key'),
  })
  return respond(result, (data) => {
    const row = (data ?? {}) as Record<string, unknown>
    return {
      id: typeof row.id === 'string' ? row.id : '',
      message: typeof row.message === 'string' ? row.message : 'Thanks — your review has been submitted.',
    }
  })
}
