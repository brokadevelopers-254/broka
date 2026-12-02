// What the account tabs badge (GET): unread order updates, store
// conversations with a reply not yet read, and - for a store's owner - new
// orders, orders waiting on the store and customers waiting for a reply.
import type { NextRequest } from 'next/server'

import { callApi, respond } from '@/lib/session'

export const dynamic = 'force-dynamic'

export async function GET(req: NextRequest) {
  return respond(await callApi(req, '/notifications/summary'))
}
