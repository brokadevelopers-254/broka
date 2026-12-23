import { createHash } from 'node:crypto'

import { fireEvent, render, screen, waitFor, within } from '@testing-library/react'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'

import type { NotificationSettings, UpdatesFeed } from '@/lib/notifications'
import { releaseBeforeSignOut, resetPushConfig, syncForUser } from '@/lib/push-client'
import { resetPwaInstall } from '@/lib/pwa-install'
import { resetSession } from '@/lib/session-client'
import { json, SIGNED_IN, stubFetch } from '@/test/fixtures'

import { NotificationCenter } from './NotificationCenter'
import { NotificationOptIn } from './NotificationOptIn'

// BROKA's public key as the API gives it: a P-256 point, base64url.
const KEY_BYTES = new Uint8Array(65).map((_, i) => (i === 0 ? 4 : i))
const KEY = Buffer.from(KEY_BYTES).toString('base64url')
const owner = (userId: string) => createHash('sha256').update(`broka-push-owner:${userId}`).digest('hex')

const ANDROID = 'Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 Chrome/131.0 Mobile Safari/537.36'
const IPHONE = 'Mozilla/5.0 (iPhone; CPU iPhone OS 17_4 like Mac OS X) AppleWebKit/605.1.15 Version/17.4 Mobile/15E148 Safari/604.1'

interface FakeOptions {
  permission?: NotificationPermission
  /** What the person answers when the browser asks. */
  answer?: NotificationPermission
  /** A subscription this browser already holds. */
  existing?: string | null
  ua?: string
  standalone?: boolean
}

/** A browser that can do web push, with nothing asked of the person until a test says so. */
function fakeBrowser({ permission = 'default', answer = 'granted', existing = null, ua = ANDROID, standalone = false }: FakeOptions = {}) {
  const make = (endpoint: string) => ({
    endpoint,
    options: { applicationServerKey: KEY_BYTES.buffer },
    toJSON: () => ({ endpoint, keys: { p256dh: 'B'.repeat(87), auth: 'a'.repeat(22) } }),
    unsubscribe: vi.fn(async () => true),
  })
  const state = { current: existing ? make(existing) : null as ReturnType<typeof make> | null }
  const pushManager = {
    getSubscription: vi.fn(async () => state.current),
    subscribe: vi.fn(async () => (state.current = make('https://fcm.googleapis.com/fcm/send/new-one'))),
  }
  const registration = { pushManager }
  Object.defineProperty(navigator, 'serviceWorker', {
    configurable: true,
    value: { register: vi.fn(async () => registration), ready: Promise.resolve(registration), getRegistration: vi.fn(async () => registration) },
  })
  Object.defineProperty(navigator, 'userAgent', { configurable: true, get: () => ua })
  vi.stubGlobal('PushManager', function PushManager() {})
  const notification = {
    permission,
    requestPermission: vi.fn(async () => {
      notification.permission = answer
      return answer
    }),
  }
  vi.stubGlobal('Notification', notification)
  vi.stubGlobal('matchMedia', (query: string) => ({
    matches: standalone && query.includes('standalone'),
    media: query,
    addEventListener: () => {},
    removeEventListener: () => {},
  }))
  return { notification, pushManager, state }
}

function api(over: Record<string, Parameters<typeof stubFetch>[0][string]> = {}) {
  return stubFetch({
    '/api/stores/session': json(SIGNED_IN),
    '/api/stores/push/config': json({ enabled: true, public_key: KEY }),
    '/api/stores/push/subscription': json({ id: 'w1' }, 201),
    '/api/stores/push/sync': json({ bound: false, cleared: false }),
    ...over,
  })
}

const enableButton = () => screen.findByRole('button', { name: 'Enable order and message notifications' })

beforeEach(() => {
  resetSession()
  resetPushConfig()
  resetPwaInstall()
  localStorage.clear()
})

/** Chrome's install offer, as the browser dispatches it after load. */
function fireInstallPrompt(outcome: 'accepted' | 'dismissed' = 'accepted') {
  const prompt = vi.fn(async () => {})
  const event = new Event('beforeinstallprompt')
  Object.assign(event, { prompt, userChoice: Promise.resolve({ outcome, platform: 'web' }) })
  window.dispatchEvent(event)
  return { prompt, event }
}

afterEach(() => {
  delete (navigator as { serviceWorker?: unknown }).serviceWorker
  delete (navigator as { userAgent?: unknown }).userAgent
})

describe('asking for browser notifications', () => {
  it('never asks on its own: the page says what they are for, and the browser asks only after the press', async () => {
    const browser = fakeBrowser()
    const stub = api()
    render(<NotificationOptIn context="order" />)
    const button = await enableButton()
    expect(screen.getByText(/when the store answers this order/)).toBeTruthy()
    expect(browser.notification.requestPermission).not.toHaveBeenCalled()
    expect(browser.pushManager.subscribe).not.toHaveBeenCalled()
    expect(stub.to('/api/stores/push/subscription', 'POST')).toHaveLength(0)

    fireEvent.click(button)
    expect(await screen.findByTestId('push-enabled')).toBeTruthy()
    expect(browser.notification.requestPermission).toHaveBeenCalledTimes(1)
    expect(browser.pushManager.subscribe).toHaveBeenCalledWith({ userVisibleOnly: true, applicationServerKey: KEY_BYTES })
    const sent = stub.to('/api/stores/push/subscription', 'POST')
    expect(sent).toHaveLength(1)
    // A new choice, from the press: not a restore.
    expect(sent[0]!.body).toMatchObject({ endpoint: 'https://fcm.googleapis.com/fcm/send/new-one', restore: false })
    expect(localStorage.getItem('broka_push_owner')).toBe(owner('u1'))
  })

  it('a "no" from the browser is said plainly, and nothing is registered', async () => {
    const browser = fakeBrowser({ answer: 'denied' })
    const stub = api()
    render(<NotificationOptIn context="messages" />)
    fireEvent.click(await enableButton())
    expect((await screen.findByRole('heading', { name: 'Browser notifications' })).closest('section')!.textContent).toMatch(
      /blocked for BROKA/,
    )
    expect(browser.pushManager.subscribe).not.toHaveBeenCalled()
    expect(stub.to('/api/stores/push/subscription')).toHaveLength(0)
  })

  it('on an iPhone in Safari, explains adding BROKA to the Home Screen instead - and asks nothing', async () => {
    const browser = fakeBrowser({ ua: IPHONE })
    api()
    render(<NotificationOptIn context="order" />)
    const card = await screen.findByTestId('push-ios')
    expect(card.textContent).toMatch(/Add to Home Screen/)
    expect(card.textContent).toMatch(/iOS 16\.4/)
    expect(screen.queryByRole('button', { name: 'Enable order and message notifications' })).toBeNull()
    expect(browser.notification.requestPermission).not.toHaveBeenCalled()
  })

  it('opened from the Home Screen on an iPhone, offers the button', async () => {
    fakeBrowser({ ua: IPHONE, standalone: true })
    api()
    render(<NotificationOptIn context="order" />)
    expect(await enableButton()).toBeTruthy()
  })

  it('blocked in this browser: nothing beside an order; the settings say how to change it', async () => {
    fakeBrowser({ permission: 'denied' })
    api()
    const { unmount } = render(<NotificationOptIn context="order" />)
    // Given a moment to look, it still shows nothing.
    await new Promise((r) => setTimeout(r, 30))
    expect(screen.queryByRole('region')).toBeNull()
    expect(screen.queryByTestId('push-denied')).toBeNull()
    unmount()
    render(<NotificationOptIn context="settings" />)
    expect((await screen.findByTestId('push-denied')).textContent).toMatch(/site settings/)
  })

  it('"Not now" puts it away for a while, on this browser', async () => {
    fakeBrowser()
    api()
    const { unmount } = render(<NotificationOptIn context="order" />)
    fireEvent.click(await screen.findByRole('button', { name: 'Not now' }))
    expect(screen.queryByTestId('push-offer')).toBeNull()
    expect(Number(localStorage.getItem('broka_push_snoozed_until'))).toBeGreaterThan(Date.now())
    unmount()
    render(<NotificationOptIn context="order" />)
    await new Promise((r) => setTimeout(r, 30))
    expect(screen.queryByTestId('push-offer')).toBeNull()
  })

  it("isn't offered when BROKA hasn't switched browser notifications on", async () => {
    const browser = fakeBrowser()
    api({ '/api/stores/push/config': json({ enabled: false, public_key: null }) })
    render(<NotificationOptIn context="order" />)
    await new Promise((r) => setTimeout(r, 30))
    expect(screen.queryByTestId('push-offer')).toBeNull()
    expect(browser.notification.requestPermission).not.toHaveBeenCalled()
  })
})

describe('adding BROKA to an Android Home Screen', () => {
  it('captures beforeinstallprompt, shows the button beside the opt-in, and installs on press', async () => {
    fakeBrowser()
    api()
    const { prompt } = fireInstallPrompt('accepted')
    render(<NotificationOptIn context="order" />)
    const install = await screen.findByRole('button', { name: 'Add BROKA to Home Screen' })
    expect(await enableButton()).toBeTruthy()
    // Capturing the event never prompts the person on its own.
    expect(prompt).not.toHaveBeenCalled()

    fireEvent.click(install)
    await waitFor(() => expect(prompt).toHaveBeenCalledTimes(1))
    // One press, one use: the button is gone for this page.
    await waitFor(() => expect(screen.queryByTestId('pwa-install')).toBeNull())
  })

  it('hides the button when the browser prompt is dismissed', async () => {
    fakeBrowser()
    api()
    const { prompt } = fireInstallPrompt('dismissed')
    render(<NotificationOptIn context="messages" />)
    fireEvent.click(await screen.findByRole('button', { name: 'Add BROKA to Home Screen' }))
    await waitFor(() => expect(prompt).toHaveBeenCalledTimes(1))
    await waitFor(() => expect(screen.queryByTestId('pwa-install')).toBeNull())
  })

  it('"Not now" snoozes the install offer for 14 days too', async () => {
    fakeBrowser()
    api()
    fireInstallPrompt()
    const { unmount } = render(<NotificationOptIn context="order" />)
    await screen.findByRole('button', { name: 'Add BROKA to Home Screen' })
    fireEvent.click(await screen.findByRole('button', { name: 'Not now' }))
    expect(screen.queryByTestId('pwa-install')).toBeNull()
    expect(Number(localStorage.getItem('broka_push_snoozed_until'))).toBeGreaterThan(Date.now())
    unmount()
    render(<NotificationOptIn context="order" />)
    await new Promise((r) => setTimeout(r, 30))
    expect(screen.queryByTestId('pwa-install')).toBeNull()
  })

  it('hides the button once the app is installed', async () => {
    fakeBrowser()
    api()
    fireInstallPrompt()
    render(<NotificationOptIn context="order" />)
    await screen.findByRole('button', { name: 'Add BROKA to Home Screen' })
    window.dispatchEvent(new Event('appinstalled'))
    await waitFor(() => expect(screen.queryByTestId('pwa-install')).toBeNull())
  })

  it('never offers install while BROKA is already open from the Home Screen', async () => {
    fakeBrowser({ standalone: true })
    api()
    fireInstallPrompt()
    render(<NotificationOptIn context="order" />)
    expect(await enableButton()).toBeTruthy()
    expect(screen.queryByTestId('pwa-install')).toBeNull()
  })
})

describe('a browser is not an account', () => {
  it("someone else's subscription on this browser is unbound on the server and dropped here when another person signs in", async () => {
    const browser = fakeBrowser({ permission: 'granted', existing: 'https://fcm.googleapis.com/fcm/send/previous-person' })
    localStorage.setItem('broka_push_owner', owner('u-previous'))
    const stub = api({ '/api/stores/push/sync': json({ bound: false, cleared: true }) })
    const previous = browser.state.current!
    expect(await syncForUser('u1')).toBe('default')
    expect(stub.to('/api/stores/push/sync', 'POST')[0]!.body).toEqual({ endpoint: 'https://fcm.googleapis.com/fcm/send/previous-person' })
    expect(previous.unsubscribe).toHaveBeenCalled()
    expect(browser.pushManager.subscribe).not.toHaveBeenCalled()
    expect(localStorage.getItem('broka_push_owner')).toBeNull()
    // The permission the last person gave is not the new person's choice.
    expect(browser.notification.requestPermission).not.toHaveBeenCalled()
    expect(stub.to('/api/stores/push/subscription')).toHaveLength(0)
  })

  it('the person who turned them on gets them back when they sign in again here, without being asked', async () => {
    const browser = fakeBrowser({ permission: 'granted' })
    localStorage.setItem('broka_push_owner', owner('u1'))
    const stub = api()
    expect(await syncForUser('u1')).toBe('enabled')
    expect(browser.notification.requestPermission).not.toHaveBeenCalled()
    // A restore: the server refuses it if they have since turned browser notifications off.
    expect(stub.to('/api/stores/push/subscription', 'POST')[0]!.body).toMatchObject({ restore: true })
  })

  it("a restore the server refuses (turned off for the account) is dropped, and they're not asked", async () => {
    const browser = fakeBrowser({ permission: 'granted' })
    localStorage.setItem('broka_push_owner', owner('u1'))
    api({
      '/api/stores/push/subscription': json(
        { error: { code: 'WEB_PUSH_TURNED_OFF', message: 'Browser notifications are off for your account.' } },
        409,
      ),
    })
    expect(await syncForUser('u1')).toBe('default')
    expect(browser.state.current!.unsubscribe).toHaveBeenCalled()
    expect(localStorage.getItem('broka_push_owner')).toBeNull()
    expect(browser.notification.requestPermission).not.toHaveBeenCalled()
  })

  it('signing out turns them off for the account on the server and in the browser, before the session ends', async () => {
    const browser = fakeBrowser({ permission: 'granted', existing: 'https://fcm.googleapis.com/fcm/send/mine' })
    localStorage.setItem('broka_push_owner', owner('u1'))
    const stub = api()
    await releaseBeforeSignOut()
    expect(stub.to('/api/stores/push/subscription', 'DELETE')[0]!.body).toEqual({ endpoint: 'https://fcm.googleapis.com/fcm/send/mine' })
    expect(browser.state.current!.unsubscribe).toHaveBeenCalled()
    // Kept: the same person signing in here again gets them back; nobody else does.
    expect(localStorage.getItem('broka_push_owner')).toBe(owner('u1'))
  })
})

const feed: UpdatesFeed = {
  unread: 1,
  items: [
    {
      id: 'n1', order_id: 'o1', kind: 'seller_accepted', role: 'buyer', title: 'Clanix accepted your order',
      body: 'Confirm it to go ahead.', created_at: '2026-11-18T05:00:00Z', read: false,
    },
    {
      id: 'n2', order_id: 'o2', kind: 'submitted', role: 'seller', title: 'New order request',
      body: 'BK-2002 - 1 item.', created_at: '2026-11-18T04:00:00Z', read: true,
    },
  ],
}

const settings = (over: Partial<NotificationSettings['preferences']> = {}): NotificationSettings => ({
  preferences: {
    order_sms: { enabled: true, chosen: false, category: 'transactional' },
    message_reminder_sms: { enabled: true, chosen: false, category: 'transactional' },
    browser_push: { enabled: false, chosen: false, category: 'transactional' },
    marketing_sms: { enabled: false, chosen: false, category: 'marketing' },
    ...over,
  },
  phone: '+254 7•• ••• 678',
  phone_verified: true,
  quiet_hours: { start: '21:00', end: '07:00', timezone: 'Africa/Nairobi' },
  browsers: [],
  web_push: { available: true },
})

describe("the account's updates", () => {
  it("lists every order update, unread ones marked, each opening the order on the account's side of it", async () => {
    stubFetch({
      '/api/stores/session': json(SIGNED_IN),
      '/api/stores/notifications/feed': json(feed),
      '/api/stores/notifications/preferences': json(settings()),
    })
    render(<NotificationCenter />)
    const rows = await screen.findAllByTestId('update')
    expect(rows.map((r) => r.getAttribute('href'))).toEqual(['/store/orders/o1', '/store/seller/orders/o2'])
    expect(rows[0]!.textContent).toMatch(/^Unread: Clanix accepted your order/)
    expect(rows[1]!.textContent).not.toMatch(/Unread/)
  })

  it('texts about orders and conversations are on until turned off; offers are off until turned on - each a choice of its own', async () => {
    const stub = stubFetch({
      '/api/stores/session': json(SIGNED_IN),
      '/api/stores/notifications/feed': json(feed),
      '/api/stores/notifications/preferences': (c) =>
        c.method === 'GET' ? json(settings()) : json(settings({ marketing_sms: { enabled: true, chosen: true, category: 'marketing' } })),
    })
    render(<NotificationCenter />)
    const panel = await screen.findByTestId('sms-preferences')
    const orders = within(panel).getByRole('switch', { name: 'Texts about orders' }) as HTMLInputElement
    const offers = within(panel).getByRole('switch', { name: 'Offers and news from BROKA' }) as HTMLInputElement
    expect(orders.checked).toBe(true)
    expect(offers.checked).toBe(false)
    expect(panel.textContent).toContain('+254 7•• ••• 678')
    expect(panel.textContent).toMatch(/between 21:00 and 07:00/)

    fireEvent.click(offers)
    await waitFor(() => expect(stub.to('/api/stores/notifications/preferences', 'POST')).toHaveLength(1))
    // Only the one that changed, and where.
    expect(stub.to('/api/stores/notifications/preferences', 'POST')[0]!.body).toEqual({ marketing_sms: true, source: 'settings' })
    await waitFor(() => expect(offers.checked).toBe(true))
  })

  it('email announcements are on until turned off and email offers are a yes of their own', async () => {
    const withEmail = (over: Partial<NotificationSettings['preferences']> = {}) =>
      settings({
        marketing_email: { enabled: false, chosen: false, category: 'marketing' },
        announcement_email: { enabled: true, chosen: false, category: 'announcement' },
        ...over,
      })
    const stub = stubFetch({
      '/api/stores/session': json(SIGNED_IN),
      '/api/stores/notifications/feed': json(feed),
      '/api/stores/notifications/preferences': (c) =>
        c.method === 'GET'
          ? json(withEmail())
          : json(withEmail({ announcement_email: { enabled: false, chosen: true, category: 'announcement' } })),
    })
    render(<NotificationCenter />)
    const panel = await screen.findByTestId('email-preferences')
    const offers = within(panel).getByRole('switch', { name: 'Offers and news by email' }) as HTMLInputElement
    const news = within(panel).getByRole('switch', { name: 'Announcements by email' }) as HTMLInputElement
    expect(offers.checked).toBe(false)
    expect(news.checked).toBe(true)
    fireEvent.click(news)
    await waitFor(() => expect(stub.to('/api/stores/notifications/preferences', 'POST')).toHaveLength(1))
    expect(stub.to('/api/stores/notifications/preferences', 'POST')[0]!.body).toEqual({
      announcement_email: false,
      source: 'settings',
    })
    await waitFor(() => expect(news.checked).toBe(false))
  })

  it('shows no email choices to an API that does not offer them', async () => {
    stubFetch({
      '/api/stores/session': json(SIGNED_IN),
      '/api/stores/notifications/feed': json(feed),
      '/api/stores/notifications/preferences': json(settings()),
    })
    render(<NotificationCenter />)
    await screen.findByTestId('sms-preferences')
    expect(screen.queryByTestId('email-preferences')).toBeNull()
  })

  it('"Mark all read" marks only this account\'s updates, then reads them again', async () => {
    const stub = stubFetch({
      '/api/stores/session': json(SIGNED_IN),
      '/api/stores/notifications/feed': json(feed),
      '/api/stores/notifications/preferences': json(settings()),
      '/api/stores/notifications/read': json({ unread: 0 }),
    })
    render(<NotificationCenter />)
    fireEvent.click(await screen.findByRole('button', { name: 'Mark all read' }))
    await waitFor(() => expect(stub.to('/api/stores/notifications/feed', 'GET').length).toBeGreaterThanOrEqual(2))
    expect(stub.to('/api/stores/notifications/read', 'POST')[0]!.body).toEqual({ all: true })
  })
})
