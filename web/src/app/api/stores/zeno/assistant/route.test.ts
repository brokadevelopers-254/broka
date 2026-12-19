// @vitest-environment node
//
// POST /api/stores/zeno/assistant: authenticated proxy to POST /zeno/assistant/turn.
// Verifies cross-site protection, httpOnly cookie authentication (never auth: false),
// fixed webstore context, history validation/clipping, stripping of app-only actions
// and backend metadata, and 401 / refresh handling.
import { NextRequest } from 'next/server'
import { afterEach, describe, expect, it, vi } from 'vitest'

import { API_URL } from '@/lib/server-config'
import { json, stubFetch } from '@/test/fixtures'

import { POST as assistantPost } from './route'

const api = (path: string) => `${API_URL}${path}`
const FROM_PAGE = { 'x-broka-web': '1' }

function req(
  init: { body?: unknown; headers?: Record<string, string>; cookies?: Record<string, string> } = {},
) {
  const headers: Record<string, string> = { ...init.headers }
  if (init.cookies) headers.cookie = Object.entries(init.cookies).map(([k, v]) => `${k}=${v}`).join('; ')
  if (init.body !== undefined) headers['content-type'] = 'application/json'
  return new NextRequest('https://broka.co.ke/api/stores/zeno/assistant', {
    method: 'POST',
    headers,
    body: init.body === undefined ? undefined : JSON.stringify(init.body),
  })
}

afterEach(() => vi.unstubAllGlobals())

describe('POST /api/stores/zeno/assistant', () => {
  it('refuses cross-site requests without X-Broka-Web: 1', async () => {
    const { fn } = stubFetch({})
    const res = await assistantPost(req({ body: { message: 'Hello', history: [] }, cookies: { broka_at: 'tok' } }))
    expect(res.status).toBe(403)
    expect(fn).not.toHaveBeenCalled()
  })

  it('returns 401 when unauthenticated without calling the backend', async () => {
    const { fn } = stubFetch({})
    const res = await assistantPost(req({ body: { message: 'Help me pay with escrow', history: [] }, headers: FROM_PAGE }))
    expect(res.status).toBe(401)
    expect((await res.json()).error.code).toBe('SIGNED_OUT')
    expect(fn).not.toHaveBeenCalled()
  })

  it('rejects empty messages with 400', async () => {
    const { fn } = stubFetch({})
    const res = await assistantPost(req({ body: { message: '   ', history: [] }, headers: FROM_PAGE, cookies: { broka_at: 'tok' } }))
    expect(res.status).toBe(400)
    expect(fn).not.toHaveBeenCalled()
  })

  it('forwards authenticated turns to /zeno/assistant/turn with webstore context and strips actions/metadata', async () => {
    const { to } = stubFetch({
      [api('/zeno/assistant/turn')]: json({
        reply: 'If the seller refuses to release the item, raise a dispute with the escrow provider before the inspection window closes.',
        suggestions: ["Done - what's next?", 'Repeat this step'],
        action: { type: 'CALL', contact: 'Seller', requires_confirmation: true },
        source: 'model',
        model_calls: 1,
        facts: ['escrow'],
        guarded: [],
      }),
    })

    const history = [
      { role: 'user', content: 'Help me pay with escrow' },
      { role: 'assistant', content: 'Step 1 of 7 · Buying with Kenya Escrow' },
    ]
    const res = await assistantPost(
      req({
        body: {
          message: 'What if the seller refuses to release the item?',
          history,
          user_id: 'fake-user',
          listing_id: 'fake-listing',
          mode: 'voice',
          language: 'swahili',
        },
        headers: FROM_PAGE,
        cookies: { broka_at: 'access-123' },
      }),
    )

    expect(res.status).toBe(200)
    const sent = to(api('/zeno/assistant/turn'))
    expect(sent).toHaveLength(1)
    expect(sent[0]!.headers.authorization).toBe('Bearer access-123')
    expect(sent[0]!.body).toEqual({
      message: 'What if the seller refuses to release the item?',
      history,
      language: 'english',
      mode: 'text',
      screen_context: 'escrow_services',
    })

    const data = await res.json()
    expect(data).toEqual({
      reply: 'If the seller refuses to release the item, raise a dispute with the escrow provider before the inspection window closes.',
      suggestions: ["Done - what's next?", 'Repeat this step'],
      link: null,
    })
    expect(data).not.toHaveProperty('action')
    expect(data).not.toHaveProperty('model_calls')
    expect(data).not.toHaveProperty('facts')
    expect(data).not.toHaveProperty('guarded')
  })

  it('renews an expired access token via the refresh cookie and retries once', async () => {
    const { to } = stubFetch({
      [api('/zeno/assistant/turn')]: (c) =>
        c.headers.authorization === 'Bearer old'
          ? json({ detail: 'Token expired' }, 401)
          : json({ reply: 'In simpler terms, the escrow service holds your payment safely.', suggestions: ["Done - what's next?"] }),
      [api('/auth/token/refresh')]: json({ access_token: 'new-tok', refresh_token: 'new-ref' }),
    })

    const res = await assistantPost(
      req({
        body: { message: "I didn't understand.", history: [] },
        headers: FROM_PAGE,
        cookies: { broka_at: 'old', broka_rt: 'ref-1' },
      }),
    )
    expect(res.status).toBe(200)
    expect((await res.json()).reply).toContain('In simpler terms')
    expect(to(api('/zeno/assistant/turn'))).toHaveLength(2)
    expect(res.headers.getSetCookie().some((c) => c.startsWith('broka_at=new-tok'))).toBe(true)
  })
})
