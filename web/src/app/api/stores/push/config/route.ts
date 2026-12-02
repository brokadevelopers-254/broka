// Whether BROKA can send this browser notifications, and the public VAPID
// key to subscribe with (GET). Public by design - the key is how a browser
// knows a push came from BROKA - and nothing else is in it.
import type { NextRequest } from 'next/server'

import { callApi, respond } from '@/lib/session'

export const dynamic = 'force-dynamic'

export async function GET(req: NextRequest) {
  const result = await callApi(req, '/notifications/web-push/config', { auth: false })
  return respond(result, (data) => {
    const d = (data ?? {}) as Record<string, unknown>
    const key = typeof d.public_key === 'string' && /^[A-Za-z0-9_-]{40,120}$/.test(d.public_key) ? d.public_key : null
    return { enabled: d.enabled === true && key !== null, public_key: key }
  })
}
