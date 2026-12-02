// @vitest-environment node
//
// The service worker as browsers run it: the exact text /store/sw.js serves
// (lib/service-worker.ts), evaluated against a stand-in for the worker's
// global scope. What matters: a notification is shown only for whoever is
// signed in on this browser now - anyone else's is a generic "sign in to
// see it", and the browser is unbound from them; a tap opens only a page of
// this site's store pages; and "shown" and "clicked" are reported with the
// notification's own token.
import { createHash } from 'node:crypto'

import { describe, expect, it, vi } from 'vitest'

import { GET as serveWorker } from '@/app/store/sw.js/route'

import { SERVICE_WORKER_SCOPE, SERVICE_WORKER_SOURCE } from './service-worker'

const ORIGIN = 'https://broka.co.ke'
const tag = (userId: string) => createHash('sha256').update(`broka-recipient:${userId}`).digest('hex').slice(0, 24)

type Listener = (event: Record<string, unknown>) => void

interface Who {
  /** What /api/stores/session answers: a user id, nobody, or a failure. */
  session: { user: string } | 'nobody' | 'unreachable'
  windows?: Array<{ url: string; focus: ReturnType<typeof vi.fn> }>
}

function worker({ session, windows = [] }: Who) {
  const listeners: Record<string, Listener> = {}
  const shown: Array<{ title: string; options: Record<string, unknown> }> = []
  const posted: Array<{ url: string; body: unknown }> = []
  const opened: string[] = []
  const subscription = { endpoint: 'https://fcm.googleapis.com/fcm/send/this-browser' }
  const self = {
    location: { origin: ORIGIN },
    addEventListener: (name: string, fn: Listener) => {
      listeners[name] = fn
    },
    skipWaiting: vi.fn(),
    clients: {
      claim: vi.fn(async () => undefined),
      matchAll: vi.fn(async () => windows),
      openWindow: vi.fn(async (url: string) => {
        opened.push(url)
      }),
    },
    registration: {
      showNotification: vi.fn(async (title: string, options: Record<string, unknown>) => {
        shown.push({ title, options })
      }),
      pushManager: { getSubscription: vi.fn(async () => subscription), subscribe: vi.fn() },
    },
  }
  const fetchStub = vi.fn(async (url: string, init?: RequestInit) => {
    if (url === '/api/stores/session') {
      if (session === 'unreachable') throw new TypeError('offline')
      const body = session === 'nobody' ? { signed_in: false } : { signed_in: true, user: { id: session.user, name: 'x' } }
      return new Response(JSON.stringify(body), { status: 200 })
    }
    posted.push({ url, body: init?.body ? JSON.parse(String(init.body)) : undefined })
    return new Response('{}', { status: 202 })
  })
  // The worker's own globals, nothing of the test's.
  new Function('self', 'fetch', 'crypto', 'TextEncoder', 'AbortController', 'URL', SERVICE_WORKER_SOURCE)(
    self,
    fetchStub,
    globalThis.crypto,
    TextEncoder,
    AbortController,
    URL,
  )
  const fire = async (name: string, event: Record<string, unknown>) => {
    let work: Promise<unknown> = Promise.resolve()
    listeners[name]!({ ...event, waitUntil: (p: Promise<unknown>) => (work = p) })
    await work
  }
  return { self, shown, posted, opened, fire, listeners }
}

const payload = (over: Record<string, unknown> = {}) => ({
  v: 1,
  title: 'Clanix accepted your order',
  body: 'Order BK-7K3F9QX2 - open it to confirm.',
  url: '/store/orders/o1',
  tag: 'order-BK-7K3F9QX2',
  d: 'delivery-0001',
  t: 'receipt-token-0001',
  r: tag('u1'),
  ...over,
})

const push = (data: unknown) => ({
  data: {
    json: () => {
      if (typeof data === 'string') return JSON.parse(data)
      return data
    },
  },
})

describe('the storefront service worker', () => {
  it('shows a notification to the person it is for, collapsed by its tag, and reports it shown', async () => {
    const sw = worker({ session: { user: 'u1' } })
    await sw.fire('push', push(payload()))
    expect(sw.shown).toHaveLength(1)
    expect(sw.shown[0]!.title).toBe('Clanix accepted your order')
    expect(sw.shown[0]!.options).toMatchObject({
      body: 'Order BK-7K3F9QX2 - open it to confirm.',
      tag: 'order-BK-7K3F9QX2',
      data: { url: '/store/orders/o1', d: 'delivery-0001', t: 'receipt-token-0001' },
    })
    expect(sw.posted).toEqual([
      { url: '/api/stores/push/receipt', body: { d: 'delivery-0001', t: 'receipt-token-0001', e: 'shown' } },
    ])
  })

  it("never shows one person's notification to someone else signed in on the browser - and unbinds it from them", async () => {
    const sw = worker({ session: { user: 'u2' } })
    await sw.fire('push', push(payload()))
    expect(sw.shown).toHaveLength(1)
    expect(sw.shown[0]!.title).toBe('BROKA')
    expect(sw.shown[0]!.options.body).toBe('You have a new update on BROKA. Sign in to see it.')
    expect(JSON.stringify(sw.shown)).not.toMatch(/Clanix|BK-7K3F9QX2|orders\/o1/)
    expect(sw.posted).toEqual([
      { url: '/api/stores/push/sync', body: { endpoint: 'https://fcm.googleapis.com/fcm/send/this-browser' } },
      { url: '/api/stores/push/receipt', body: { d: 'delivery-0001', t: 'receipt-token-0001', e: 'shown_generic' } },
    ])
  })

  it('with nobody signed in, says only that there is an update', async () => {
    const sw = worker({ session: 'nobody' })
    await sw.fire('push', push(payload()))
    expect(sw.shown[0]!.title).toBe('BROKA')
    expect(sw.posted.map((p) => p.url)).toEqual(['/api/stores/push/receipt'])
  })

  it("shows the notification when this site can't be asked - it carries nothing private by construction", async () => {
    const sw = worker({ session: 'unreachable' })
    await sw.fire('push', push(payload()))
    expect(sw.shown[0]!.title).toBe('Clanix accepted your order')
  })

  it("shows a generic notification for anything that isn't BROKA's", async () => {
    for (const data of ['not json at all', { v: 2, title: 'Phish', body: 'Click here' }, null]) {
      const sw = worker({ session: { user: 'u1' } })
      await sw.fire('push', data === null ? { data: null } : push(data))
      expect(sw.shown[0]!.title).toBe('BROKA')
    }
  })

  it('a notification opens only a page of the store pages on this site', async () => {
    for (const url of ['https://evil.example/store/orders/o1', '//evil.example/x', '/admin', 'javascript:alert(1)']) {
      const sw = worker({ session: { user: 'u1' } })
      await sw.fire('push', push(payload({ url })))
      expect(sw.shown[0]!.options.data).toMatchObject({ url: '/store/account/notifications' })
    }
  })

  it('a tap opens the order (or brings its open tab forward) and reports the tap', async () => {
    const sw = worker({ session: { user: 'u1' } })
    const close = vi.fn()
    await sw.fire('notificationclick', {
      notification: { close, data: { url: '/store/seller/orders/o1', d: 'delivery-0001', t: 'receipt-token-0001' } },
    })
    expect(close).toHaveBeenCalled()
    expect(sw.opened).toEqual([`${ORIGIN}/store/seller/orders/o1`])
    expect(sw.posted).toEqual([
      { url: '/api/stores/push/receipt', body: { d: 'delivery-0001', t: 'receipt-token-0001', e: 'clicked' } },
    ])

    const focus = vi.fn()
    const again = worker({ session: { user: 'u1' }, windows: [{ url: `${ORIGIN}/store/orders/o1`, focus }] })
    await again.fire('notificationclick', { notification: { close: vi.fn(), data: { url: '/store/orders/o1' } } })
    expect(focus).toHaveBeenCalled()
    expect(again.opened).toEqual([])
    // No token, no receipt: nothing is reported that the notification didn't carry.
    expect(again.posted).toEqual([])
  })

  it('caches nothing and handles no page requests - it can never serve a stale order', () => {
    const sw = worker({ session: 'nobody' })
    expect(Object.keys(sw.listeners).sort()).toEqual(['activate', 'install', 'notificationclick', 'push', 'pushsubscriptionchange'])
    expect(SERVICE_WORKER_SOURCE).not.toMatch(/caches\.|addEventListener\('fetch'/)
  })

  it('is served as JavaScript for the /store/ scope, never cached for long', async () => {
    const res = serveWorker()
    expect(res.headers.get('content-type')).toContain('javascript')
    expect(res.headers.get('service-worker-allowed')).toBe(SERVICE_WORKER_SCOPE)
    expect(res.headers.get('cache-control')).toContain('no-cache')
    expect(await res.text()).toBe(SERVICE_WORKER_SOURCE)
  })
})
