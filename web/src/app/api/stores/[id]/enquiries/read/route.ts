// The buyer has the conversation with this store on screen: it is read up to
// the newest of the store's messages the page shows (POST {listing_id?,
// up_to_message_id}). That is what the unread badges count down from, and
// what stops BROKA texting the buyer about a reply they have seen - and the
// store sees "Seen", which is true. Never "read up to now": a message that
// reached the server after the page last loaded is not read.
import type { NextRequest } from 'next/server'

import { callApi, crossSite, readJson, respond, safeId } from '@/lib/session'

export async function POST(req: NextRequest, { params }: { params: Promise<{ id: string }> }) {
  const refused = crossSite(req)
  if (refused) return refused
  const storeId = safeId((await params).id)
  const body = (await readJson(req)) ?? {}
  const listingId = body.listing_id ? safeId(body.listing_id) : null
  const upTo = safeId(body.up_to_message_id)
  if (!storeId || (body.listing_id && !listingId) || !upTo) {
    return respond({ status: 400, data: { detail: { code: 'INVALID', message: 'Nothing to mark read.' } }, cookies: [] })
  }
  const path = listingId ? `/negotiate/${listingId}/mark-read` : `/negotiate/store/${storeId}/mark-read`
  return respond(await callApi(req, path, { method: 'POST', body: { up_to_message_id: upTo } }), (data) => {
    const d = (data ?? {}) as Record<string, unknown>
    return { read: true, up_to_message_id: d.up_to_message_id ?? upTo }
  })
}
