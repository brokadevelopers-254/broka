// The signed-in account's notification choices: read them (GET) and change
// them (POST {order_sms?, message_reminder_sms?, browser_push?,
// marketing_sms?, marketing_email?, announcement_email?, source?}). Only true/false for the known choices is passed
// on - a missing tick is no change, never a default - and where it was made
// (the settings page, the checkout, the message box), for the consent record.
import type { NextRequest } from 'next/server'

import { callApi, crossSite, readJson, respond } from '@/lib/session'

export const dynamic = 'force-dynamic'

const NAMES = [
  'order_sms', 'message_reminder_sms', 'browser_push', 'marketing_sms', 'marketing_email', 'announcement_email',
] as const
const SOURCES = new Set(['settings', 'checkout', 'messages'])

export async function GET(req: NextRequest) {
  return respond(await callApi(req, '/notifications/preferences'))
}

export async function POST(req: NextRequest) {
  const refused = crossSite(req)
  if (refused) return refused
  const body = (await readJson(req)) ?? {}
  const changes: Record<string, unknown> = {}
  for (const name of NAMES) if (typeof body[name] === 'boolean') changes[name] = body[name]
  const source = typeof body.source === 'string' && SOURCES.has(body.source) ? body.source : 'settings'
  return respond(await callApi(req, '/notifications/preferences', { method: 'PATCH', body: { ...changes, source } }))
}
