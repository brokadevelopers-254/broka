// Turn browser notifications off for the account, in every browser (POST).
import type { NextRequest } from 'next/server'

import { callApi, crossSite, respond } from '@/lib/session'

export async function POST(req: NextRequest) {
  const refused = crossSite(req)
  if (refused) return refused
  return respond(await callApi(req, '/notifications/web-push/turn-off', { method: 'POST', body: {} }))
}
