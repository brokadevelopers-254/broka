// The signed-in account's order updates, newest first (GET ?unread=1&offset=):
// the same feed the app shows, for orders placed and orders received.
import type { NextRequest } from 'next/server'

import { callApi, respond } from '@/lib/session'

export const dynamic = 'force-dynamic'

export async function GET(req: NextRequest) {
  const offset = Math.max(0, Math.floor(Number(req.nextUrl.searchParams.get('offset')) || 0))
  const q = new URLSearchParams({ limit: '30', offset: String(offset) })
  if (req.nextUrl.searchParams.get('unread') === '1') q.set('unread_only', 'true')
  return respond(await callApi(req, `/orders/notifications?${q}`))
}
