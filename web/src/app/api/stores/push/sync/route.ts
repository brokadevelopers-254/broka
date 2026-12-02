// "This browser holds this push endpoint, and this is who is signed in here
// now" (POST {endpoint}) - from the page after a sign-in, and from the
// service worker when a notification arrives for someone else. Another
// account's subscription is unbound on the server at once, so nothing of
// theirs reaches whoever uses this browser now.
import type { NextRequest } from 'next/server'

import { callApi, crossSite, readJson, respond } from '@/lib/session'

export async function POST(req: NextRequest) {
  const refused = crossSite(req)
  if (refused) return refused
  const url = (await readJson(req, 4096))?.endpoint
  if (typeof url !== 'string' || !url.startsWith('https://') || url.length > 2048) {
    return respond({ status: 400, data: { detail: { code: 'INVALID', message: 'Nothing to check.' } }, cookies: [] })
  }
  return respond(await callApi(req, '/notifications/web-push/sync', { method: 'POST', body: { endpoint: url } }), (data) => {
    const d = (data ?? {}) as Record<string, unknown>
    return { bound: d.bound === true, cleared: d.cleared === true }
  })
}
