// The signed-in owner's store conversations (GET ?store=<id>): customers
// waiting for a reply first, each with its unread count and the newest
// direct message - never Zeno's notes or a media address (the API builds it:
// GET /stores/{id}/conversations, owner only).
import type { NextRequest } from 'next/server'

import { callApi, respond, safeId } from '@/lib/session'

export const dynamic = 'force-dynamic'

export async function GET(req: NextRequest) {
  const store = safeId(req.nextUrl.searchParams.get('store'))
  if (!store) return respond({ status: 400, data: { detail: { code: 'INVALID', message: 'Which store?' } }, cookies: [] })
  return respond(await callApi(req, `/stores/${store}/conversations`))
}
