// Send a sign-in code to a phone number (POST {phone}).
import type { NextRequest } from 'next/server'

import { callApi, crossSite, readJson, respond } from '@/lib/session'

/**
 * Whether a code the API returned may reach the page. Only a development API
 * with no SMS provider returns one (backend auth/service._code_may_be_returned),
 * and only so the journey can be tried without a phone. The live site never
 * shows one, whatever the API it talks to sends: that API once ran as
 * "development" with texts switched on, and the page showed every visitor
 * the code for any number typed in.
 */
function mayShowCode(): boolean {
  return process.env.VERCEL_ENV !== 'production'
}

export async function POST(req: NextRequest) {
  const refused = crossSite(req)
  if (refused) return refused
  const body = await readJson(req)
  const phone = typeof body?.phone === 'string' ? body.phone.trim().slice(0, 32) : ''
  if (!phone) {
    return respond({ status: 400, data: { detail: { code: 'PHONE_REQUIRED', message: 'Enter your phone number.' } }, cookies: [] })
  }
  const result = await callApi(req, '/auth/otp/sign-in/request', { method: 'POST', body: { phone }, auth: false })
  return respond(result, (data) => {
    const d = (data ?? {}) as Record<string, unknown>
    return {
      phone: d.phone,
      account_exists: d.account_exists === true,
      expires_in_seconds: d.expires_in_seconds,
      ...(typeof d.debug_code === 'string' && mayShowCode() ? { debug_code: d.debug_code } : {}),
    }
  })
}
