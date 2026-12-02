// Where a reminder text's conversation link goes (GET /store/account/chat/<code>
// asks this): the signed-in account's own side of that conversation. Only
// the conversation's two people are answered; anyone else gets 404.
import type { NextRequest } from 'next/server'

import { callApi, respond } from '@/lib/session'

export const dynamic = 'force-dynamic'

const CODE = /^[A-Za-z0-9]{6,16}$/

export async function GET(req: NextRequest, { params }: { params: Promise<{ code: string }> }) {
  const code = (await params).code
  if (!CODE.test(code)) {
    return respond({ status: 404, data: { detail: { code: 'LINK_NOT_FOUND', message: 'That link isn’t for this account.' } }, cookies: [] })
  }
  const result = await callApi(req, `/notifications/links/conversation/${encodeURIComponent(code)}`)
  return respond(result, (data) => {
    const d = (data ?? {}) as Record<string, unknown>
    // Only a path on this site's store pages: nothing from the answer is
    // used as an address otherwise.
    const path = typeof d.path === 'string' && d.path.startsWith('/store/') && !d.path.startsWith('//') ? d.path : null
    return { role: d.role, path }
  })
}
