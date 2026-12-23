// @vitest-environment node
import { NextRequest } from 'next/server'
import { afterEach, describe, expect, it, vi } from 'vitest'

import { API_URL } from '@/lib/server-config'
import { json, stubFetch } from '@/test/fixtures'

import { POST as createStoreReview } from './[id]/reviews/route'

const api = (path: string) => `${API_URL}${path}`
const ctx = (id: string) => ({ params: Promise.resolve({ id }) })

function request(
  path: string,
  body?: unknown,
  init: { headers?: Record<string, string>; cookies?: Record<string, string> } = {},
) {
  const headers: Record<string, string> = {
    'x-broka-web': '1',
    ...(body !== undefined ? { 'content-type': 'application/json' } : {}),
    ...init.headers,
  }
  if (init.cookies) {
    headers.cookie = Object.entries(init.cookies).map(([k, v]) => `${k}=${v}`).join('; ')
  }
  return new NextRequest(`https://broka.co.ke${path}`, {
    method: 'POST',
    headers,
    body: body === undefined ? undefined : JSON.stringify(body),
  })
}

afterEach(() => vi.unstubAllGlobals())

describe('POST /api/stores/[id]/reviews', () => {
  it('forwards the buyer session, rating, trimmed comment and idempotency key', async () => {
    const { fn, to } = stubFetch({
      [api('/stores/s1/reviews')]: json({ id: 'r1', message: 'Thanks — your review has been submitted.', internal: 'x' }, 201),
    })
    const res = await createStoreReview(
      request('/api/stores/s1/reviews', { rating: 5, comment: '  Great store.  ', store_id: 'ignored' }, {
        cookies: { broka_at: 'tok-1' },
        headers: { 'x-idempotency-key': 'idem-123' },
      }),
      ctx('s1'),
    )
    expect(res.status).toBe(201)
    expect(await res.json()).toEqual({ id: 'r1', message: 'Thanks — your review has been submitted.' })
    expect(to(api('/stores/s1/reviews'), 'POST')).toHaveLength(1)
    const sent = to(api('/stores/s1/reviews'), 'POST')[0]!
    expect(sent.headers.authorization).toBe('Bearer tok-1')
    expect(sent.headers['x-idempotency-key']).toBe('idem-123')
    expect(sent.body).toEqual({ rating: 5, comment: 'Great store.' })
    expect(fn).toHaveBeenCalledTimes(1)
  })

  it('refuses cross-site posts without calling the API', async () => {
    const { fn } = stubFetch({})
    const noHeader = new NextRequest('https://broka.co.ke/api/stores/s1/reviews', {
      method: 'POST',
      headers: { 'content-type': 'application/json', cookie: 'broka_at=tok' },
      body: JSON.stringify({ rating: 5 }),
    })
    expect((await createStoreReview(noHeader, ctx('s1'))).status).toBe(403)
    const crossSite = await createStoreReview(
      request('/api/stores/s1/reviews', { rating: 5 }, {
        cookies: { broka_at: 'tok' },
        headers: { 'sec-fetch-site': 'cross-site' },
      }),
      ctx('s1'),
    )
    expect(crossSite.status).toBe(403)
    expect(fn).not.toHaveBeenCalled()
  })

  it('returns 401 for a signed-out visitor without calling the API', async () => {
    const { fn } = stubFetch({})
    const res = await createStoreReview(request('/api/stores/s1/reviews', { rating: 4 }), ctx('s1'))
    expect(res.status).toBe(401)
    expect((await res.json()).error.code).toBe('SIGNED_OUT')
    expect(fn).not.toHaveBeenCalled()
  })

  it('rejects invalid store ids, ratings and over-long comments before calling the API', async () => {
    const { fn } = stubFetch({})
    expect((await createStoreReview(
      request('/api/stores/bad/reviews', { rating: 5 }, { cookies: { broka_at: 'tok' } }),
      ctx('../bad'),
    )).status).toBe(404)
    for (const rating of [0, 6, -1, 4.5, '5', undefined]) {
      const res = await createStoreReview(
        request('/api/stores/s1/reviews', { rating }, { cookies: { broka_at: 'tok' } }),
        ctx('s1'),
      )
      expect(res.status).toBe(400)
    }
    const long = await createStoreReview(
      request('/api/stores/s1/reviews', { rating: 5, comment: 'a'.repeat(1001) }, { cookies: { broka_at: 'tok' } }),
      ctx('s1'),
    )
    expect(long.status).toBe(400)
    expect(fn).not.toHaveBeenCalled()
  })

  it('passes backend 403, 409 and 422 messages through in the web error shape', async () => {
    stubFetch({
      [api('/stores/s403/reviews')]: json({ detail: 'You can review this store once you have talked with them' }, 403),
      [api('/stores/s409/reviews')]: json({ detail: 'You have already reviewed this store' }, 409),
      [api('/stores/s422/reviews')]: json({ detail: [{ msg: 'Input should be less than or equal to 5' }] }, 422),
    })
    const r403 = await createStoreReview(
      request('/api/stores/s403/reviews', { rating: 4 }, { cookies: { broka_at: 'tok' } }), ctx('s403'))
    expect(r403.status).toBe(403)
    expect((await r403.json()).error.message).toContain('review this store')

    const r409 = await createStoreReview(
      request('/api/stores/s409/reviews', { rating: 4 }, { cookies: { broka_at: 'tok' } }), ctx('s409'))
    expect(r409.status).toBe(409)
    expect((await r409.json()).error.message).toBe('You have already reviewed this store')

    const r422 = await createStoreReview(
      request('/api/stores/s422/reviews', { rating: 4 }, { cookies: { broka_at: 'tok' } }), ctx('s422'))
    expect(r422.status).toBe(422)
    expect(typeof (await r422.json()).error.message).toBe('string')
  })
})
