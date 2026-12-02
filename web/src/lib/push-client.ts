'use client'

// Browser notifications on the storefront (the Push API, through the service
// worker at /store/sw.js - lib/service-worker.ts).
//
// NEVER ON ITS OWN
// ================
// Nothing here asks the browser for permission unless the person pressed
// "Enable order and message notifications" (enablePush). Loading a page only
// looks at what is already true: whether this browser can do it, whether it
// already said yes.
//
// A BROWSER IS NOT AN ACCOUNT
// ===========================
// A subscription is this browser's, and BROKA binds it to the account AND
// the signed-in session that turned it on (backend api/models/notification
// .py). So:
//   * signing out turns it off for that account, here and on the server
//     (releaseBeforeSignOut), before the session ends;
//   * when someone signs in, the page tells the server which endpoint the
//     browser holds (syncForUser): if it was another account's, the server
//     unbinds it at once and this browser stops showing that account's
//     updates. The next person only gets notifications here if they turn
//     them on themselves - a permission another person granted is not
//     their choice;
//   * the person who turned them on gets them back, without being asked
//     again, when they sign in here again (the marker below is theirs).

import { webFetch } from './web-api'
import { SERVICE_WORKER_PATH, SERVICE_WORKER_SCOPE } from './service-worker'

export type PushState =
  /** This browser has no service workers or no Push API. */
  | 'unsupported'
  /** iPhone or iPad in Safari: notifications need BROKA on the Home Screen first. */
  | 'ios_home_screen'
  /** BROKA hasn't switched browser notifications on (no VAPID key on the server). */
  | 'unavailable'
  /** Not asked yet in this browser. */
  | 'default'
  /** The person said no, or blocked the site: only the browser's settings can change it. */
  | 'denied'
  /** On, for this account. */
  | 'enabled'

/** The hash of the account that turned notifications on in this browser. */
const OWNER_KEY = 'broka_push_owner'

function nav(): Navigator | null {
  return typeof navigator === 'undefined' ? null : navigator
}

export function isIos(): boolean {
  const n = nav()
  if (!n) return false
  // iPadOS reports itself as a Mac; a Mac with a touch screen is an iPad.
  return /iPad|iPhone|iPod/.test(n.userAgent) || (n.platform === 'MacIntel' && n.maxTouchPoints > 1)
}

export function isStandalone(): boolean {
  if (typeof window === 'undefined') return false
  const legacy = (nav() as Navigator & { standalone?: boolean } | null)?.standalone === true
  return legacy || (typeof window.matchMedia === 'function' && window.matchMedia('(display-mode: standalone)').matches)
}

/** What this browser can do, before asking anything of the person. */
export function browserSupport(): 'supported' | 'unsupported' | 'ios_home_screen' {
  if (typeof window === 'undefined') return 'unsupported'
  const n = nav()
  const capable = Boolean(n && 'serviceWorker' in n && 'PushManager' in window && 'Notification' in window)
  // Safari on iPhone and iPad shows web notifications only for a site added
  // to the Home Screen and opened from there (iOS 16.4 and later).
  if (isIos() && !isStandalone()) return 'ios_home_screen'
  return capable ? 'supported' : 'unsupported'
}

async function sha256(text: string): Promise<string> {
  const digest = await crypto.subtle.digest('SHA-256', new TextEncoder().encode(text))
  return Array.from(new Uint8Array(digest), (b) => b.toString(16).padStart(2, '0')).join('')
}

const ownerTag = (userId: string) => sha256(`broka-push-owner:${userId}`)

function readOwner(): string | null {
  try {
    return localStorage.getItem(OWNER_KEY)
  } catch {
    return null
  }
}

function writeOwner(value: string | null) {
  try {
    if (value) localStorage.setItem(OWNER_KEY, value)
    else localStorage.removeItem(OWNER_KEY)
  } catch {
    // Private mode: the browser simply asks again next time.
  }
}

function keyBytes(base64url: string): Uint8Array<ArrayBuffer> {
  const padded = (base64url + '='.repeat((4 - (base64url.length % 4)) % 4)).replace(/-/g, '+').replace(/_/g, '/')
  const raw = atob(padded)
  const out = new Uint8Array(new ArrayBuffer(raw.length))
  for (let i = 0; i < raw.length; i++) out[i] = raw.charCodeAt(i)
  return out
}

function sameKey(a: ArrayBuffer | null | undefined, b: Uint8Array): boolean {
  if (!a) return false
  const x = new Uint8Array(a)
  return x.length === b.length && x.every((v, i) => v === b[i])
}

let config: Promise<{ enabled: boolean; public_key: string | null }> | null = null

/** Whether BROKA can send browser notifications, and the key to subscribe with. */
export function pushConfig() {
  if (!config) {
    config = webFetch<{ enabled: boolean; public_key: string | null }>('/api/stores/push/config').then((r) =>
      r.ok ? r.data : { enabled: false, public_key: null },
    )
    // A failed read is not kept: the next look asks again.
    void config.then((c) => {
      if (!c.enabled) config = null
    })
  }
  return config
}

/** Tests: forget the server's answer. */
export function resetPushConfig() {
  config = null
}

async function registration(): Promise<ServiceWorkerRegistration | null> {
  const n = nav()
  if (!n?.serviceWorker) return null
  try {
    await n.serviceWorker.register(SERVICE_WORKER_PATH, { scope: SERVICE_WORKER_SCOPE })
    return await n.serviceWorker.ready
  } catch {
    return null
  }
}

async function existingSubscription(): Promise<PushSubscription | null> {
  const n = nav()
  if (!n?.serviceWorker) return null
  try {
    const reg = await n.serviceWorker.getRegistration(SERVICE_WORKER_SCOPE)
    return (await reg?.pushManager.getSubscription()) ?? null
  } catch {
    return null
  }
}

/** Where this browser stands, for the signed-in `userId`. Asks nothing. */
export async function pushState(userId: string | null): Promise<PushState> {
  const support = browserSupport()
  if (support !== 'supported') return support
  const cfg = await pushConfig()
  if (!cfg.enabled) return 'unavailable'
  if (Notification.permission === 'denied') return 'denied'
  if (Notification.permission !== 'granted' || !userId) return 'default'
  const sub = await existingSubscription()
  return sub && readOwner() === (await ownerTag(userId)) ? 'enabled' : 'default'
}

export type EnableResult = { ok: true } | { ok: false; state: PushState; message: string }

/**
 * The person pressed "Enable order and message notifications": the browser
 * asks them, then this browser is subscribed and registered for their account.
 */
export async function enablePush(userId: string, options: { restore?: boolean } = {}): Promise<EnableResult> {
  const support = browserSupport()
  if (support !== 'supported') {
    return { ok: false, state: support, message: 'This browser can’t show notifications from BROKA.' }
  }
  // Asked first, straight from the press: Safari lets a page ask only in
  // direct response to one, so nothing is awaited before it. (The button is
  // only offered once the server said notifications are on - pushState.)
  const permission = Notification.permission === 'default' ? await Notification.requestPermission() : Notification.permission
  if (permission !== 'granted') {
    return {
      ok: false,
      state: permission === 'denied' ? 'denied' : 'default',
      message: 'Notifications are not allowed for BROKA in this browser.',
    }
  }
  const cfg = await pushConfig()
  if (!cfg.enabled || !cfg.public_key) {
    return { ok: false, state: 'unavailable', message: 'Notifications aren’t available just now. Try again later.' }
  }
  const reg = await registration()
  if (!reg) return { ok: false, state: 'unsupported', message: 'This browser couldn’t set up notifications.' }
  const key = keyBytes(cfg.public_key)
  let sub = await reg.pushManager.getSubscription()
  // Subscribed with an older key (BROKA's keys were changed): it would be
  // refused by the push service, so it is replaced.
  if (sub && !sameKey(sub.options?.applicationServerKey, key)) {
    await sub.unsubscribe().catch(() => undefined)
    sub = null
  }
  try {
    sub = sub ?? (await reg.pushManager.subscribe({ userVisibleOnly: true, applicationServerKey: key }))
  } catch {
    return { ok: false, state: 'default', message: 'This browser couldn’t set up notifications. Try again.' }
  }
  // `restore`: put back what this person turned on here before - not a new
  // choice, so the server records none, and refuses it if they have since
  // turned browser notifications off for the account.
  const r = await webFetch('/api/stores/push/subscription', {
    method: 'POST',
    body: { ...sub.toJSON(), restore: options.restore === true },
  })
  if (!r.ok) {
    if (options.restore) {
      await sub.unsubscribe().catch(() => undefined)
      writeOwner(null)
    }
    return { ok: false, state: 'default', message: r.error.message }
  }
  writeOwner(await ownerTag(userId))
  return { ok: true }
}

/** Turn notifications off in this browser (the person pressed "Turn off"). */
export async function disablePush(): Promise<void> {
  const sub = await existingSubscription()
  if (sub) {
    await webFetch('/api/stores/push/subscription', { method: 'DELETE', body: { endpoint: sub.endpoint } })
    await sub.unsubscribe().catch(() => undefined)
  }
  writeOwner(null)
}

/**
 * Signing out: this browser stops getting the account's notifications - on
 * the server while the session can still say so, and in the browser. The
 * owner marker stays, so the same person signing in here again gets them
 * back without being asked; nobody else does.
 */
export async function releaseBeforeSignOut(): Promise<void> {
  const sub = await existingSubscription()
  if (!sub) return
  await webFetch('/api/stores/push/subscription', { method: 'DELETE', body: { endpoint: sub.endpoint } })
  await sub.unsubscribe().catch(() => undefined)
}

/**
 * Someone is signed in on this page. A subscription this browser holds is
 * shown to the server: another account's is unbound there and dropped here;
 * the same person's follows their new session - and if they turned
 * notifications on here before, they are turned back on, without a prompt
 * (the browser's permission is theirs).
 */
export async function syncForUser(userId: string): Promise<PushState> {
  const support = browserSupport()
  if (support !== 'supported') return support
  const mine = readOwner() === (await ownerTag(userId))
  const sub = await existingSubscription()
  if (sub) {
    const r = await webFetch<{ bound: boolean; cleared: boolean }>('/api/stores/push/sync', {
      method: 'POST',
      body: { endpoint: sub.endpoint },
    })
    if (r.ok && r.data.bound && mine) return 'enabled'
    if (!mine) {
      // Another person's subscription: not this one's to keep.
      await sub.unsubscribe().catch(() => undefined)
      writeOwner(null)
      return Notification.permission === 'denied' ? 'denied' : 'default'
    }
  }
  if (mine && Notification.permission === 'granted') {
    const again = await enablePush(userId, { restore: true })
    if (again.ok) return 'enabled'
  }
  return pushState(userId)
}
