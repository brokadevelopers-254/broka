// One turn of Zeno as BROKA's conversational assistant on the website (POST
// {message, history}): the API's POST /zeno/assistant/turn - the same
// endpoint as the app's Zeno tab, a model behind everything that is not a
// walkthrough step or a written scam answer.
//
// Signed-in only, as the API endpoint is: callApi sends the session from the
// httpOnly cookies, renews it once, and refuses honestly with 401 when the
// visitor is not signed in. The page never sees a token.
//
// The body is rebuilt here from the fields this site uses - message, history,
// language English, text mode, the escrow-services context - so nothing else
// the page sent (a user id, listing id, transaction detail) reaches the API.
import { type NextRequest } from 'next/server'

import { callApi, crossSite, readJson, respond } from '@/lib/session'
import { assistantRequest, guideTurn } from '@/lib/zeno-guide'

export const dynamic = 'force-dynamic'

export async function POST(req: NextRequest) {
  const refused = crossSite(req)
  if (refused) return refused
  // Twelve entries of up to 2,000 characters, the message, and the fixed fields.
  const body = await readJson(req, 32_768)
  const sent = body ? assistantRequest(body) : null
  if (!sent) {
    return respond({ status: 400, data: { detail: { code: 'INVALID', message: 'Say something to Zeno first.' } }, cookies: [] })
  }
  const result = await callApi(req, '/zeno/assistant/turn', { method: 'POST', body: sent })
  return respond(result, guideTurn)
}
