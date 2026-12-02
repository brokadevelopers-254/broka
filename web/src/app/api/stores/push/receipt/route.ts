// From the service worker: it showed a notification, or the person tapped it
// (POST {d, t, e}). No session is needed or sent on - the site is usually
// closed when a notification arrives - the token the notification carried
// (inside its encrypted payload) is what the API checks. This is the only
// way a browser notification is ever recorded as delivered or opened.
import type { NextRequest } from 'next/server'

import { callApi, crossSite, readJson, respond } from '@/lib/session'

const TOKEN = /^[A-Za-z0-9_-]{8,64}$/
const EVENTS = new Set(['shown', 'shown_generic', 'clicked'])

export async function POST(req: NextRequest) {
  const refused = crossSite(req)
  if (refused) return refused
  const body = await readJson(req, 1024)
  const d = body?.d
  const t = body?.t
  const e = body?.e
  if (typeof d !== 'string' || !TOKEN.test(d) || typeof t !== 'string' || !TOKEN.test(t) || typeof e !== 'string' || !EVENTS.has(e)) {
    return respond({ status: 400, data: { detail: { code: 'INVALID', message: 'Not a receipt.' } }, cookies: [] })
  }
  return respond(await callApi(req, '/notifications/web-push/receipt', { method: 'POST', body: { d, t, e }, auth: false }))
}
