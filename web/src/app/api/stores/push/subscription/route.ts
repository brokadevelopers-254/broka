// This browser's notifications for the signed-in account: turn them on
// (POST, the browser's push subscription) or off (DELETE {endpoint}). The
// server binds a subscription to the session the request is signed in with
// (backend api/domains/notifications/router.py), so it ends with that
// session. Only the subscription's own fields are passed on.
import type { NextRequest } from 'next/server'

import { callApi, crossSite, readJson, respond } from '@/lib/session'

const KEY = /^[A-Za-z0-9_-]{8,200}$/

function endpoint(value: unknown): string | null {
  return typeof value === 'string' && value.startsWith('https://') && value.length <= 2048 ? value : null
}

const invalid = () =>
  respond({ status: 400, data: { detail: { code: 'INVALID', message: 'This browser’s notification details couldn’t be read.' } }, cookies: [] })

export async function POST(req: NextRequest) {
  const refused = crossSite(req)
  if (refused) return refused
  const body = await readJson(req, 6144)
  const keys = (body?.keys ?? {}) as Record<string, unknown>
  const url = endpoint(body?.endpoint)
  if (!url || typeof keys.p256dh !== 'string' || !KEY.test(keys.p256dh) || typeof keys.auth !== 'string' || !KEY.test(keys.auth)) {
    return invalid()
  }
  return respond(await callApi(req, '/notifications/web-push/subscriptions', {
    method: 'POST',
    body: {
      endpoint: url,
      keys: { p256dh: keys.p256dh, auth: keys.auth },
      previous_endpoint: endpoint(body?.previous_endpoint) ?? undefined,
      restore: body?.restore === true,
    },
  }))
}

export async function DELETE(req: NextRequest) {
  const refused = crossSite(req)
  if (refused) return refused
  const url = endpoint((await readJson(req, 4096))?.endpoint)
  if (!url) return invalid()
  return respond(await callApi(req, '/notifications/web-push/unsubscribe', { method: 'POST', body: { endpoint: url } }))
}
