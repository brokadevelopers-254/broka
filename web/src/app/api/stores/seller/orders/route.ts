// The signed-in store owner's orders (GET ?store=<id>&group=&offset=). The
// API checks the caller owns the store and answers 403/404 otherwise.
import type { NextRequest } from 'next/server'

import { callApi, respond, safeId } from '@/lib/session'

export const dynamic = 'force-dynamic'

const GROUPS = new Set(['needs_action', 'new', 'awaiting_buyer', 'to_fulfil', 'ready_or_dispatched',
  'delivered', 'completed', 'closed', 'open', 'all'])

export async function GET(req: NextRequest) {
  const store = safeId(req.nextUrl.searchParams.get('store'))
  if (!store) return respond({ status: 400, data: { detail: { code: 'INVALID', message: 'Which store?' } }, cookies: [] })
  const group = req.nextUrl.searchParams.get('group') ?? 'needs_action'
  const offset = Math.max(0, Math.floor(Number(req.nextUrl.searchParams.get('offset')) || 0))
  const q = new URLSearchParams({ group: GROUPS.has(group) ? group : 'needs_action', limit: '20', offset: String(offset), sort: 'updated' })
  return respond(await callApi(req, `/stores/${store}/orders?${q}`))
}
