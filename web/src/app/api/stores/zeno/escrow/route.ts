// One turn of Zeno's escrow walkthrough on the website (POST {message,
// history}): the API's public guide, POST /zeno/escrow-guide/turn - the app's
// walkthrough, word for word, with no model behind it (lib/zeno-guide.ts).
//
// No session is sent: the guide is the same for everyone, so a visitor who
// hasn't signed in is walked through it too, and nothing about the account
// of one who has reaches it. The API limits it by the visitor's address,
// which callApi passes on (lib/forward.ts).
import { type NextRequest } from 'next/server'

import { callApi, crossSite, readJson, respond } from '@/lib/session'
import { guideRequest, guideTurn } from '@/lib/zeno-guide'

export const dynamic = 'force-dynamic'

export async function POST(req: NextRequest) {
  const refused = crossSite(req)
  if (refused) return refused
  // Twelve entries of up to 2,000 characters, and the message.
  const body = await readJson(req, 32_768)
  const sent = body ? guideRequest(body) : null
  if (!sent) {
    return respond({ status: 400, data: { detail: { code: 'INVALID', message: 'Say something to Zeno first.' } }, cookies: [] })
  }
  return respond(await callApi(req, '/zeno/escrow-guide/turn', { method: 'POST', body: sent, auth: false }), guideTurn)
}
