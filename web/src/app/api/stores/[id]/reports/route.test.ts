// @vitest-environment node
import { NextRequest } from 'next/server'
import { afterEach, describe, expect, it, vi } from 'vitest'

import { API_URL } from '@/lib/server-config'
import { json, stubFetch } from '@/test/fixtures'

import { POST } from './route'

const api = (path: string) => `${API_URL}${path}`
const FROM_PAGE = { 'x-broka-web': '1' }

function request(path: string, init: { body?: unknown; headers?: Record<string, string>; cookies?: Record<string, string> } = {}) {
  const headers: Record<string, string> = { ...init.headers }
  if (init.cookies) headers.cookie = Object.entries(init.cookies).map(([k, v]) => `${k}=${v}`).join('; ')
  if (init.body !== undefined) headers['content-type'] = 'application/json'
  return new NextRequest(`https://broka.co.ke${path}`, {
    method: init.body === undefined ? 'GET' : 'POST', headers,
    body: init.body === undefined ? undefined : JSON.stringify(init.body),
  })
}

const ctx = { params: Promise.resolve({ id: 's1' }) }

afterEach(() => vi.unstubAllGlobals())

describe('store owner reports API', () => {
  it('forwards the buyer session, report and idempotency key', async () => {
    const { to } = stubFetch({ [api('/stores/s1/reports')]: json({ id: 'r1', status: 'open' }, 201) })
    const response = await POST(request('/api/stores/s1/reports', {
      headers: { ...FROM_PAGE, 'x-idempotency-key': 'report-key-123' },
      cookies: { broka_at: 'token' },
      body: { category: 'safety', description: 'The owner asked for an off-platform payment.' },
    }), ctx)

    expect(response.status).toBe(201)
    const [call] = to(api('/stores/s1/reports'))
    expect(call?.headers.authorization).toBe('Bearer token')
    expect(call?.headers['x-idempotency-key']).toBe('report-key-123')
    expect(call?.body).toEqual({ category: 'safety', description: 'The owner asked for an off-platform payment.' })
  })

  it('refuses cross-site posts and invalid descriptions without calling the API', async () => {
    const { fn } = stubFetch({})
    const crossSite = await POST(request('/api/stores/s1/reports', {
      body: { description: 'The owner asked for an off-platform payment.' },
    }), ctx)
    expect(crossSite.status).toBe(403)

    const invalid = await POST(request('/api/stores/s1/reports', {
      headers: FROM_PAGE,
      body: { description: 'short' },
    }), ctx)
    expect(invalid.status).toBe(400)
    expect(fn).not.toHaveBeenCalled()
  })

  it('returns the normal signed-out error when there is no session', async () => {
    const response = await POST(request('/api/stores/s1/reports', {
      headers: FROM_PAGE,
      body: { description: 'The owner asked for an off-platform payment.' },
    }), ctx)
    expect(response.status).toBe(401)
    expect(await response.json()).toMatchObject({ error: { code: 'SIGNED_OUT' } })
  })
})
