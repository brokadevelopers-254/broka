// @vitest-environment node
//
// The storefront's routes for telling people about their orders and
// conversations, and for a store answering them from the website: browser
// notifications, the account's choices, the links in texts, and the store's
// own orders and conversations. As everywhere in /api/stores: only known
// fields are passed on, nothing a page sends can name a status or a sender,
// and a page on another site can't act for anyone.
import { NextRequest } from 'next/server'
import { afterEach, describe, expect, it, vi } from 'vitest'

import { API_URL } from '@/lib/server-config'
import { json, stubFetch } from '@/test/fixtures'

import { POST as markStoreThreadRead } from './[id]/enquiries/read/route'
import { GET as chatLink } from './links/chat/[code]/route'
import { GET as orderLink } from './links/order/[reference]/route'
import { GET as readPreferences, POST as changePreferences } from './notifications/preferences/route'
import { POST as markUpdatesRead } from './notifications/read/route'
import { GET as pushConfig } from './push/config/route'
import { POST as pushReceipt } from './push/receipt/route'
import { DELETE as unsubscribe, POST as subscribe } from './push/subscription/route'
import { POST as pushSync } from './push/sync/route'
import { GET as storeThreads } from './seller/conversations/route'
import { POST as markCustomerRead } from './seller/conversations/read/route'
import { POST as reply } from './seller/conversations/reply/route'
import { GET as customerThread } from './seller/conversations/thread/route'
import { GET as storeOrders } from './seller/orders/route'
import { POST as storeAction } from './seller/orders/[orderId]/[action]/route'
import { POST as createAccount } from './session/account/route'
import { POST as verifyCode } from './session/verify/route'

const api = (path: string) => `${API_URL}${path}`
const FROM_PAGE = { 'x-broka-web': '1' }
const SIGNED = { broka_at: 'tok' }

function request(
  path: string,
  init: { method?: string; body?: unknown; headers?: Record<string, string>; cookies?: Record<string, string> } = {},
) {
  const headers: Record<string, string> = { ...init.headers }
  if (init.cookies) headers.cookie = Object.entries(init.cookies).map(([k, v]) => `${k}=${v}`).join('; ')
  if (init.body !== undefined) headers['content-type'] = 'application/json'
  return new NextRequest(`https://broka.co.ke${path}`, {
    method: init.method ?? (init.body === undefined ? 'GET' : 'POST'),
    headers,
    body: init.body === undefined ? undefined : JSON.stringify(init.body),
  })
}

const ctx = <T,>(params: T) => ({ params: Promise.resolve(params) })
const post = (path: string, body: unknown, cookies: Record<string, string> = SIGNED) =>
  request(path, { body, headers: FROM_PAGE, cookies })

afterEach(() => vi.unstubAllGlobals())

describe('signing in on a browser someone else used', () => {
  const verified = {
    ok: true, account_exists: true, access_token: 'A2', refresh_token: 'R2', user_id: 'u2', name: 'Baraka', phone: '+254700000002',
  }

  it('ends the session the browser held before - so what it turned on ends with it - then signs the new person in', async () => {
    const { to, calls } = stubFetch({
      [api('/auth/otp/sign-in/verify')]: json(verified),
      [api('/auth/token/revoke')]: new Response(null, { status: 204 }),
    })
    const res = await verifyCode(
      request('/api/stores/session/verify', {
        body: { phone: '0700000002', code: '123456' },
        headers: FROM_PAGE,
        cookies: { broka_at: 'A1', broka_rt: 'R1-previous' },
      }),
    )
    expect(res.status).toBe(200)
    const revoked = to(api('/auth/token/revoke'))
    expect(revoked).toHaveLength(1)
    expect(revoked[0]!.body).toEqual({ refresh_token: 'R1-previous' })
    // The old session is ended by its own refresh token, not as anyone.
    expect(revoked[0]!.headers.authorization).toBeUndefined()
    expect(calls.map((c) => c.url)).toEqual([api('/auth/otp/sign-in/verify'), api('/auth/token/revoke')])
    expect(res.headers.getSetCookie().find((c) => c.startsWith('broka_rt='))).toContain('broka_rt=R2')
  })

  it('ends nothing when the browser had no session, or when the code was wrong', async () => {
    const fresh = stubFetch({ [api('/auth/otp/sign-in/verify')]: json(verified) })
    await verifyCode(request('/api/stores/session/verify', { body: { phone: '0700000002', code: '123456' }, headers: FROM_PAGE }))
    expect(fresh.to(api('/auth/token/revoke'))).toHaveLength(0)

    const wrong = stubFetch({ [api('/auth/otp/sign-in/verify')]: json({ detail: 'Wrong code' }, 400) })
    await verifyCode(
      request('/api/stores/session/verify', {
        body: { phone: '0700000002', code: '000000' },
        headers: FROM_PAGE,
        cookies: { broka_rt: 'R1-previous' },
      }),
    )
    // A wrong code signs nobody in, so the person signed in here stays so.
    expect(wrong.to(api('/auth/token/revoke'))).toHaveLength(0)
  })

  it('creating an account on the browser ends the session it held too - and only once the account exists', async () => {
    const ticked = { name: 'Chebet', age_confirmed: true, terms_accepted: true, privacy_acknowledged: true }
    const cookies = { broka_pv: 'PHONE-PROOF-0123456789', broka_rt: 'R1-previous' }
    const made = stubFetch({
      [api('/auth/otp/sign-in/register')]: json({ user_id: 'u3', name: 'Chebet', access_token: 'A3', refresh_token: 'R3' }, 201),
      [api('/auth/token/revoke')]: new Response(null, { status: 204 }),
    })
    const res = await createAccount(request('/api/stores/session/account', { body: ticked, headers: FROM_PAGE, cookies }))
    expect(res.status).toBe(200)
    expect(made.to(api('/auth/token/revoke'))[0]!.body).toEqual({ refresh_token: 'R1-previous' })

    const refused = stubFetch({ [api('/auth/otp/sign-in/register')]: json({ detail: 'Accept the Terms to continue.' }, 400) })
    await createAccount(request('/api/stores/session/account', { body: { name: 'Chebet' }, headers: FROM_PAGE, cookies }))
    expect(refused.to(api('/auth/token/revoke'))).toHaveLength(0)
  })
})

describe("a store's actions on its orders, from the website", () => {
  const order = { id: 'o1', role: 'seller', status: 'awaiting_buyer_confirmation' }
  const act = (action: string, body: unknown, headers: Record<string, string> = FROM_PAGE) =>
    storeAction(request(`/api/stores/seller/orders/o1/${action}`, { body, headers, cookies: SIGNED }), ctx({ orderId: 'o1', action }))

  it('accepts with a delivery charge in whole cents, and passes nothing else', async () => {
    const { to } = stubFetch({ [api('/orders/o1/accept')]: json(order) })
    const res = await act('accept', { delivery_fee_minor: 25_000, seller_note: 'Ready tomorrow', status: 'completed', buyer_id: 'x' })
    expect(res.status).toBe(200)
    expect(to(api('/orders/o1/accept'))[0]!.body).toEqual({ delivery_fee_minor: 25_000, seller_note: 'Ready tomorrow' })
    // A charge that isn't a whole number of cents is left out - the API keeps what it had.
    await act('accept', { delivery_fee_minor: 250.5 })
    await act('accept', { delivery_fee_minor: -1 })
    await act('accept', { delivery_fee_minor: '250' })
    for (const call of to(api('/orders/o1/accept')).slice(1)) expect(call.body).toEqual({})
  })

  it('accepts immediately when asked, and declines with a known reason code only', async () => {
    const { to } = stubFetch({ [api('/orders/o1/accept')]: json(order), [api('/orders/o1/decline')]: json(order) })
    await act('accept', { confirm_immediately: true, delivery_fee_minor: 20_000 })
    await act('accept', { confirm_immediately: 'yes' })
    await act('decline', { reason_code: 'out_of_stock', reason: 'All sold' })
    await act('decline', { reason_code: 'bad_code', reason: 'x' })
    const accepts = to(api('/orders/o1/accept'), 'POST').map((c) => c.body)
    expect(accepts[0]).toEqual({ confirm_immediately: true, delivery_fee_minor: 20_000 })
    expect(accepts[1]).toEqual({})
    const declines = to(api('/orders/o1/decline'), 'POST').map((c) => c.body)
    expect(declines[0]).toEqual({ reason_code: 'out_of_stock', reason: 'All sold' })
    expect(declines[1]).toEqual({ reason: 'x' })
  })

  it('proposes changes line by line, by the order line and nothing else', async () => {
    const { to } = stubFetch({ [api('/orders/o1/propose')]: json(order) })
    await act('propose', {
      items: [
        { item_id: 'i1', quantity: 1, unit_price_minor: 1_450_000, name: 'cheaper' },
        { item_id: '../x', quantity: 2.5 },
      ],
      fulfilment: 'teleport',
      delivery_fee_minor: 30_000,
    })
    expect(to(api('/orders/o1/propose'))[0]!.body).toEqual({
      items: [
        { item_id: 'i1', quantity: 1, unit_price_minor: 1_450_000 },
        // Refused by the API (no such line, not a quantity) rather than guessed.
        { item_id: '', quantity: -1 },
      ],
      delivery_fee_minor: 30_000,
    })
  })

  it("reports only the store's own payment reports - never the buyer's", async () => {
    const { to } = stubFetch({ [api('/orders/o1/payment-reports')]: json(order, 201) })
    await act('payment-reports', { kind: 'seller_confirmed_receipt', reference: 'QWE123' })
    await act('payment-reports', { kind: 'buyer_reported_payment_sent' })
    const [own, buyers] = to(api('/orders/o1/payment-reports')).map((c) => c.body)
    expect(own).toEqual({ kind: 'seller_confirmed_receipt', reference: 'QWE123' })
    expect(buyers).toEqual({})
  })

  it('reporting delivered sends nothing but the report: only the buyer completes an order', async () => {
    const { to } = stubFetch({ [api('/orders/o1/delivered')]: json({ ...order, status: 'delivered' }) })
    await act('delivered', { status: 'completed', confirm_received: true })
    expect(to(api('/orders/o1/delivered'))[0]!.body).toEqual({})
    expect(to(api('/orders/o1/received'))).toHaveLength(0)
  })

  it('forwards a seller payment-deadline extension approval with an empty body, and keeps buyer-only routes closed', async () => {
    const { to } = stubFetch({ [api('/orders/o1/payment-extension')]: json(order) })
    const res = await act('payment-extension', { payment_deadline_at: '2099-01-01T00:00:00Z', status: 'expired' })
    expect(res.status).toBe(200)
    expect(to(api('/orders/o1/payment-extension'))[0]!.body).toEqual({})
    expect((await act('payment-extension-request', {})).status).toBe(404)
  })

  it("refuses anything that isn't one of the store's actions, without calling the API", async () => {
    const { fn } = stubFetch({})
    for (const action of ['received', 'confirm', 'expire', 'constructor', '__proto__', 'payment-arrangement']) {
      expect((await act(action, {})).status).toBe(404)
    }
    const res = await storeAction(
      request('/api/stores/seller/orders/x/accept', { body: {}, headers: FROM_PAGE, cookies: SIGNED }),
      ctx({ orderId: '../admin', action: 'accept' }),
    )
    expect(res.status).toBe(404)
    expect(fn).not.toHaveBeenCalled()
  })

  it('is refused from a page on another site', async () => {
    const { fn } = stubFetch({})
    expect((await act('accept', {}, {})).status).toBe(403)
    expect((await act('accept', {}, { ...FROM_PAGE, 'sec-fetch-site': 'cross-site' })).status).toBe(403)
    expect(fn).not.toHaveBeenCalled()
  })

  it("lists the store's orders by a known group only, newest change first", async () => {
    const { to } = stubFetch({ [api('/stores/s1/orders')]: json({ items: [], total: 0, counts: {} }) })
    await storeOrders(request('/api/stores/seller/orders?store=s1&group=new&offset=20', { cookies: SIGNED }))
    await storeOrders(request('/api/stores/seller/orders?store=s1&group=everything', { cookies: SIGNED }))
    const [first, second] = to(api('/stores/s1/orders')).map((c) => new URL(c.url).searchParams)
    expect(Object.fromEntries(first!)).toEqual({ group: 'new', limit: '20', offset: '20', sort: 'updated' })
    expect(second!.get('group')).toBe('needs_action')
    expect((await storeOrders(request('/api/stores/seller/orders?store=../x', { cookies: SIGNED }))).status).toBe(400)
  })
})

describe("a store answering its customers from the website", () => {
  it('replies through the chat engine as the store, to the customer named, with the id that makes a retry the same message', async () => {
    const { to } = stubFetch({ [api('/negotiate/direct-message')]: json({ ok: true, message: { id: 'm2' } }) })
    const res = await reply(
      post('/api/stores/seller/conversations/reply', {
        store: 's1', buyer: 'b1', me: 'u1', content: 'Yes, in stock.', client_msg_id: 'abcdefgh1234',
        sender_role: 'buyer', via_ai: true,
      }),
    )
    expect(res.status).toBe(200)
    expect(to(api('/negotiate/direct-message'))[0]!.body).toEqual({
      store_id: 's1', sender_role: 'seller', sender_id: 'u1', buyer_id: 'b1', content: 'Yes, in stock.', client_msg_id: 'abcdefgh1234',
    })
  })

  it("about a product, it is the product's conversation; long replies are cut, bad ids dropped", async () => {
    const { to } = stubFetch({ [api('/negotiate/direct-message')]: json({ ok: true }) })
    await reply(post('/api/stores/seller/conversations/reply', {
      store: 's1', buyer: 'b1', product: 'l1', me: 'u1', content: 'z'.repeat(2500), client_msg_id: 'no',
    }))
    const body = to(api('/negotiate/direct-message'))[0]!.body as Record<string, unknown>
    expect(body.listing_id).toBe('l1')
    expect(body).not.toHaveProperty('store_id')
    expect(body).not.toHaveProperty('client_msg_id')
    expect(String(body.content)).toHaveLength(2000)
  })

  it('needs the store, the customer, the account and some words - and the page itself', async () => {
    const { fn } = stubFetch({})
    for (const body of [
      { buyer: 'b1', me: 'u1', content: 'Hi' },
      { store: 's1', me: 'u1', content: 'Hi' },
      { store: 's1', buyer: 'b1', content: 'Hi' },
      { store: 's1', buyer: 'b1', me: 'u1', content: '   ' },
      { store: 's1', buyer: '../b1', me: 'u1', content: 'Hi' },
    ]) {
      expect((await reply(post('/api/stores/seller/conversations/reply', body))).status).toBe(400)
    }
    const offSite = await reply(request('/api/stores/seller/conversations/reply', {
      body: { store: 's1', buyer: 'b1', me: 'u1', content: 'Hi' }, cookies: SIGNED,
    }))
    expect(offSite.status).toBe(403)
    expect(fn).not.toHaveBeenCalled()
  })

  it("reads the customer's thread as the store sees it: the direct conversation only, the store's own ids kept", async () => {
    const { to } = stubFetch({
      [api('/negotiate/store/s1/history')]: json([
        { id: 'm1', role: 'buyer', content: 'Is it in stock?', msg_type: 'text', created_at: '2026-11-18T05:00:00Z', client_msg_id: 'buyerside123' },
        { id: 'm2', role: 'broker', content: 'Private note from Zeno', msg_type: 'text', created_at: '2026-11-18T05:01:00Z' },
        { id: 'm3', role: 'seller', content: 'Zeno drafted this', via_ai: true, msg_type: 'text', created_at: '2026-11-18T05:02:00Z' },
        { id: 'm4', role: 'seller', content: 'https://media/x.jpg', msg_type: 'image', created_at: '2026-11-18T05:03:00Z', client_msg_id: 'storeside123' },
        { id: 'm5', role: 'seller', content: '', msg_type: 'deleted', created_at: '2026-11-18T05:04:00Z' },
      ]),
    })
    const res = await customerThread(request('/api/stores/seller/conversations/thread?store=s1&buyer=b1', { cookies: SIGNED }))
    expect(new URL(to(api('/negotiate/store/s1/history'))[0]!.url).searchParams.get('buyer_id')).toBe('b1')
    const { messages } = (await res.json()) as { messages: Array<Record<string, unknown>> }
    expect(messages.map((m) => m.id)).toEqual(['m1', 'm4'])
    // A photo is a mention, never its address; only the store's own message keeps its browser id.
    expect(messages[1]).toMatchObject({ kind: 'image', content: '', client_msg_id: 'storeside123' })
    expect(messages[0]).not.toHaveProperty('client_msg_id')
  })

  it("marks read up to the customer's message on screen - the store's own conversation, or the product's", async () => {
    const { to } = stubFetch({
      [api('/negotiate/store/s1/mark-read')]: json({ status: 'ok' }),
      [api('/negotiate/l1/mark-read')]: json({ status: 'ok' }),
    })
    await markCustomerRead(post('/api/stores/seller/conversations/read', { store: 's1', buyer: 'b1', up_to_message_id: 'm1' }))
    await markCustomerRead(post('/api/stores/seller/conversations/read', { store: 's1', buyer: 'b1', product: 'l1', up_to_message_id: 'm7' }))
    expect(to(api('/negotiate/store/s1/mark-read'))[0]!.body).toEqual({ buyer_id: 'b1', up_to_message_id: 'm1' })
    expect(to(api('/negotiate/l1/mark-read'))[0]!.body).toEqual({ buyer_id: 'b1', up_to_message_id: 'm7' })
    // Never "read up to now": a read with no message named is refused here.
    expect((await markCustomerRead(post('/api/stores/seller/conversations/read', { store: 's1', buyer: 'b1' }))).status).toBe(400)
  })

  it("lists the store's conversations from the API's owner-only list", async () => {
    const { to } = stubFetch({ [api('/stores/s1/conversations')]: json({ items: [], awaiting_reply: 0, unread: 0 }) })
    expect((await storeThreads(request('/api/stores/seller/conversations?store=s1', { cookies: SIGNED }))).status).toBe(200)
    expect(to(api('/stores/s1/conversations'))[0]!.headers.authorization).toBe('Bearer tok')
  })
})

describe('the buyer reading a store conversation', () => {
  it("marks it read up to the store's newest message on screen, and never up to now", async () => {
    const { to } = stubFetch({
      [api('/negotiate/store/s1/mark-read')]: json({ status: 'ok', up_to_message_id: 'm4' }),
      [api('/negotiate/l1/mark-read')]: json({ status: 'ok' }),
    })
    const res = await markStoreThreadRead(post('/api/stores/s1/enquiries/read', { up_to_message_id: 'm4' }), ctx({ id: 's1' }))
    expect(await res.json()).toEqual({ read: true, up_to_message_id: 'm4' })
    await markStoreThreadRead(post('/api/stores/s1/enquiries/read', { listing_id: 'l1', up_to_message_id: 'm9' }), ctx({ id: 's1' }))
    expect(to(api('/negotiate/store/s1/mark-read'))[0]!.body).toEqual({ up_to_message_id: 'm4' })
    expect(to(api('/negotiate/l1/mark-read'))[0]!.body).toEqual({ up_to_message_id: 'm9' })
    const none = await markStoreThreadRead(post('/api/stores/s1/enquiries/read', {}), ctx({ id: 's1' }))
    expect(none.status).toBe(400)
  })
})

describe('browser notifications', () => {
  const subscription = {
    endpoint: 'https://fcm.googleapis.com/fcm/send/abc123',
    keys: { p256dh: 'B'.repeat(87), auth: 'a'.repeat(22) },
  }

  it('registers this browser with only the subscription itself, bound by the API to the session', async () => {
    const { to } = stubFetch({ [api('/notifications/web-push/subscriptions')]: json({ id: 'w1' }, 201) })
    const res = await subscribe(post('/api/stores/push/subscription', { ...subscription, user_id: 'someone', restore: 'yes' }))
    expect(res.status).toBe(201)
    const sent = to(api('/notifications/web-push/subscriptions'))[0]!
    expect(sent.body).toEqual({ ...subscription, restore: false })
    expect(sent.headers.authorization).toBe('Bearer tok')
  })

  it("refuses what isn't a push subscription, and a page on another site, without calling the API", async () => {
    const { fn } = stubFetch({})
    for (const body of [
      { ...subscription, endpoint: 'http://push.example/abc' },
      { ...subscription, endpoint: 'javascript:alert(1)' },
      { ...subscription, keys: { p256dh: 'not valid!', auth: 'a'.repeat(22) } },
      { endpoint: subscription.endpoint },
    ]) {
      expect((await subscribe(post('/api/stores/push/subscription', body))).status).toBe(400)
    }
    expect((await subscribe(request('/api/stores/push/subscription', { body: subscription, cookies: SIGNED }))).status).toBe(403)
    expect(fn).not.toHaveBeenCalled()
  })

  it('turning it off in this browser sends the endpoint only', async () => {
    const { to } = stubFetch({ [api('/notifications/web-push/unsubscribe')]: json({ removed: true }) })
    await unsubscribe(request('/api/stores/push/subscription', {
      method: 'DELETE', body: { endpoint: subscription.endpoint, everything: true }, headers: FROM_PAGE, cookies: SIGNED,
    }))
    expect(to(api('/notifications/web-push/unsubscribe'))[0]!.body).toEqual({ endpoint: subscription.endpoint })
  })

  it("tells the API which subscription this browser holds once someone signs in, and passes back only whether it's theirs", async () => {
    const { to } = stubFetch({
      [api('/notifications/web-push/sync')]: json({ bound: false, cleared: true, owner: 'u-previous', detail: 'x' }),
    })
    const res = await pushSync(post('/api/stores/push/sync', { endpoint: subscription.endpoint }))
    expect(await res.json()).toEqual({ bound: false, cleared: true })
    expect(to(api('/notifications/web-push/sync'))[0]!.body).toEqual({ endpoint: subscription.endpoint })
  })

  it('a receipt from the service worker needs no session and carries only its own token', async () => {
    const { to, fn } = stubFetch({ [api('/notifications/web-push/receipt')]: json({ ok: true }, 202) })
    const res = await pushReceipt(request('/api/stores/push/receipt', {
      body: { d: 'delivery_123', t: 'token-abc_123', e: 'clicked', user: 'u1' }, headers: FROM_PAGE, cookies: SIGNED,
    }))
    expect(res.status).toBe(202)
    const sent = to(api('/notifications/web-push/receipt'))[0]!
    expect(sent.body).toEqual({ d: 'delivery_123', t: 'token-abc_123', e: 'clicked' })
    expect(sent.headers.authorization).toBeUndefined()
    fn.mockClear()
    for (const body of [{ d: 'delivery_123', t: 'token-abc_123', e: 'delivered' }, { d: 'x', t: 'token-abc_123', e: 'shown' }]) {
      expect((await pushReceipt(request('/api/stores/push/receipt', { body, headers: FROM_PAGE }))).status).toBe(400)
    }
    expect(fn).not.toHaveBeenCalled()
  })

  it("passes BROKA's public key on only when it looks like one", async () => {
    const key = 'B' + 'x'.repeat(86)
    stubFetch({ [api('/notifications/web-push/config')]: json({ enabled: true, public_key: key }) })
    expect(await (await pushConfig(request('/api/stores/push/config'))).json()).toEqual({ enabled: true, public_key: key })
    stubFetch({ [api('/notifications/web-push/config')]: json({ enabled: true, public_key: '<script>' }) })
    expect(await (await pushConfig(request('/api/stores/push/config'))).json()).toEqual({ enabled: false, public_key: null })
  })
})

describe("the account's notification choices", () => {
  it('passes on only true or false for the known choices, and where the choice was made', async () => {
    const { to } = stubFetch({ [api('/notifications/preferences')]: json({ preferences: {} }) })
    await changePreferences(post('/api/stores/notifications/preferences', {
      order_sms: false, marketing_sms: 'yes', browser_push: 1, everything: true, source: 'checkout',
    }))
    await changePreferences(post('/api/stores/notifications/preferences', { message_reminder_sms: true, source: 'admin' }))
    const [first, second] = to(api('/notifications/preferences'), 'PATCH').map((c) => c.body)
    // "yes" and 1 are not a yes: a choice is a tick, never something that reads like one.
    expect(first).toEqual({ order_sms: false, source: 'checkout' })
    expect(second).toEqual({ message_reminder_sms: true, source: 'settings' })
  })

  it('reads them with the signed-in session', async () => {
    const { to } = stubFetch({ [api('/notifications/preferences')]: json({ preferences: {} }) })
    await readPreferences(request('/api/stores/notifications/preferences', { cookies: SIGNED }))
    expect(to(api('/notifications/preferences'))[0]!.headers.authorization).toBe('Bearer tok')
  })

  it('marks only valid update ids read', async () => {
    const { to } = stubFetch({ [api('/orders/notifications/read')]: json({ unread: 0 }) })
    await markUpdatesRead(post('/api/stores/notifications/read', { ids: ['n1', '../x', 7, 'n2'] }))
    expect(to(api('/orders/notifications/read'))[0]!.body).toEqual({ ids: ['n1', 'n2'], all: false })
  })
})

describe('the links in texts', () => {
  it("opens an order's link on the account's own side of it - the store's page for the store", async () => {
    stubFetch({ [api('/orders/lookup')]: json({ id: 'o1', reference: 'BK-7K3F9QX2', role: 'seller' }) })
    const res = await orderLink(request('/api/stores/links/order/BK-7K3F9QX2', { cookies: SIGNED }), ctx({ reference: 'BK-7K3F9QX2' }))
    expect(await res.json()).toEqual({ role: 'seller', path: '/store/seller/orders/o1' })
    stubFetch({ [api('/orders/lookup')]: json({ id: 'o1', role: 'buyer' }) })
    const buyer = await orderLink(request('/api/stores/links/order/BK-7K3F9QX2', { cookies: SIGNED }), ctx({ reference: 'BK-7K3F9QX2' }))
    expect(await buyer.json()).toEqual({ role: 'buyer', path: '/store/orders/o1' })
  })

  it('opens an order text link in its chat thread when the API gives a safe chat address', async () => {
    stubFetch({ [api('/orders/lookup')]: json({ id: 'o1', reference: 'BK-7K3F9QX2', role: 'buyer', chat_url: '/store/clanix/messages?order=o1' }) })
    const res = await orderLink(request('/api/stores/links/order/BK-7K3F9QX2', { cookies: SIGNED }), ctx({ reference: 'BK-7K3F9QX2' }))
    expect(await res.json()).toEqual({ role: 'buyer', path: '/store/clanix/messages?order=o1' })
    stubFetch({ [api('/orders/lookup')]: json({ id: 'o1', role: 'seller', chat_url: 'https://evil.example/x' }) })
    const evil = await orderLink(request('/api/stores/links/order/BK-7K3F9QX2', { cookies: SIGNED }), ctx({ reference: 'BK-7K3F9QX2' }))
    expect(await evil.json()).toEqual({ role: 'seller', path: '/store/seller/orders/o1' })
  })

  it("a reference that isn't one asks the API nothing, and someone else's order is not found", async () => {
    const { fn } = stubFetch({ [api('/orders/lookup')]: json({ detail: { code: 'ORDER_NOT_FOUND', message: 'Order not found' } }, 404) })
    expect((await orderLink(request('/api/stores/links/order/x', { cookies: SIGNED }), ctx({ reference: '../admin' }))).status).toBe(404)
    expect(fn).not.toHaveBeenCalled()
    const theirs = await orderLink(request('/api/stores/links/order/BK-7K3F9QX2', { cookies: SIGNED }), ctx({ reference: 'BK-7K3F9QX2' }))
    expect(theirs.status).toBe(404)
  })

  it("a conversation link goes only to a page of the store pages, whatever the answer says", async () => {
    stubFetch({ [api('/notifications/links/conversation/ABCDEFGH23')]: json({ role: 'buyer', path: '/store/clanix/messages' }) })
    const ok = await chatLink(request('/api/stores/links/chat/ABCDEFGH23', { cookies: SIGNED }), ctx({ code: 'ABCDEFGH23' }))
    expect(await ok.json()).toEqual({ role: 'buyer', path: '/store/clanix/messages' })
    for (const path of ['https://evil.example/store/x', '//evil.example/store/', '/admin']) {
      stubFetch({ [api('/notifications/links/conversation/ABCDEFGH23')]: json({ role: 'buyer', path }) })
      const res = await chatLink(request('/api/stores/links/chat/ABCDEFGH23', { cookies: SIGNED }), ctx({ code: 'ABCDEFGH23' }))
      expect((await res.json()).path).toBeNull()
    }
  })
})
