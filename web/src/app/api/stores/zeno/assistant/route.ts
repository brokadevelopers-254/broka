// Authenticated conversational Zeno assistant on the website
// (POST {message, history}): forwards to POST /zeno/assistant/turn using the
// visitor's httpOnly session cookies (callApi defaults to auth: true).
//
// Tokens never reach browser JavaScript. The payload only includes the
// validated message, bounded history, and fixed webstore context
// (language: "english", mode: "text", screen_context: "escrow_services"), plus
// an optional whitelisted guide_context for Kenya Escrow's visual guide
// (lib/zeno-guide.ts cleanGuideContext). Mobile-specific actions and internal
// backend metadata are stripped before returning the response (assistantTurn
// keeps reply, suggestions, a validated provider link and visualGuide).
import { type NextRequest } from 'next/server'

import { callApi, crossSite, readJson, respond } from '@/lib/session'
import { assistantRequest, assistantTurn } from '@/lib/zeno-guide'

export const dynamic = 'force-dynamic'

export async function POST(req: NextRequest) {
  const refused = crossSite(req)
  if (refused) return refused
  // Twelve entries of up to 2,000 characters, and the message.
  const body = await readJson(req, 32_768)
  const sent = body ? assistantRequest(body) : null
  if (!sent) {
    return respond({
      status: 400,
      data: { detail: { code: 'INVALID', message: 'Say something to Zeno first.' } },
      cookies: [],
    })
  }
  return respond(await callApi(req, '/zeno/assistant/turn', { method: 'POST', body: sent }), assistantTurn)
}
