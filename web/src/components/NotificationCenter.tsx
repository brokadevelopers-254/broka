'use client'

// The account's updates and how they reach the person: every update about
// their orders - placed, and received by their store - newest first, with
// the unread ones marked, each opening its order; and the choices: texts
// about orders, texts when a conversation is waiting, browser notifications
// in this browser, and marketing (a separate yes, off unless given).
//
// The list keeps itself current while the page is open (every 30 seconds
// it is on screen, and on coming back to the tab). Opening an order reads
// its updates.
import Link from 'next/link'
import { useCallback, useEffect, useState } from 'react'

import { type NotificationSettings, PREFERENCE_COPY, type PreferenceName, type UpdatesFeed } from '@/lib/notifications'
import { formatWhen, orderPath, sellerOrderPath } from '@/lib/orders'
import { refreshSession, signOut, useSession } from '@/lib/session-client'
import { webFetch } from '@/lib/web-api'

import account from './account.module.css'
import { EmptyState } from './EmptyState'
import { NotificationOptIn } from './NotificationOptIn'
import styles from './notifications.module.css'
import orders from './orders.module.css'
import { SignInPanel } from './SignInPanel'

const POLL_MS = 30_000
const SMS_PREFERENCES = ['order_sms', 'message_reminder_sms', 'marketing_sms'] as const
const EMAIL_PREFERENCES = ['announcement_email', 'marketing_email'] as const
type SwitchName = (typeof SMS_PREFERENCES)[number] | (typeof EMAIL_PREFERENCES)[number]
// Shown without the "on until turned off" line: a yes of its own.
const OPT_IN_ONLY: ReadonlySet<SwitchName> = new Set(['marketing_sms', 'marketing_email'])

function PreferenceSwitch({
  name,
  settings,
  busy,
  onChange,
}: {
  name: SwitchName
  settings: NotificationSettings
  busy: boolean
  onChange: (name: PreferenceName, value: boolean) => void
}) {
  const pref = settings.preferences[name]
  const copy = PREFERENCE_COPY[name]
  const id = `pref-${name}`
  if (!pref) return null
  return (
    <div className={styles.toggleRow}>
      <div>
        <p className={styles.toggleLabel} id={`${id}-label`}>
          {copy.label}
        </p>
        <p className={styles.toggleDetail} id={`${id}-detail`}>
          {copy.detail}
        </p>
        {!OPT_IN_ONLY.has(name) && (
          <p className={styles.toggleMeta}>
            {pref.chosen
              ? 'Your choice.'
              : name === 'announcement_email'
                ? 'On until you turn it off.'
                : 'On for orders and conversations you are part of - turn off any time.'}
          </p>
        )}
      </div>
      <label className={styles.switch}>
        <input
          type="checkbox"
          role="switch"
          checked={pref.enabled}
          disabled={busy}
          aria-labelledby={`${id}-label`}
          aria-describedby={`${id}-detail`}
          onChange={(e) => onChange(name, e.target.checked)}
        />
        <span className={styles.switchTrack} aria-hidden="true" />
      </label>
    </div>
  )
}

export function NotificationCenter() {
  const session = useSession()
  const signedIn = session.status === 'signed_in'
  const [feed, setFeed] = useState<UpdatesFeed | null>(null)
  const [settings, setSettings] = useState<NotificationSettings | null>(null)
  const [error, setError] = useState<string | null>(null)
  const [saving, setSaving] = useState(false)
  const [saved, setSaved] = useState<string | null>(null)
  // Bumped to read the feed, or the settings, again now.
  const [feedReads, setFeedReads] = useState(0)
  const [settingsReads, setSettingsReads] = useState(0)
  const readFeed = useCallback(() => setFeedReads((n) => n + 1), [])
  const readSettings = useCallback(() => setSettingsReads((n) => n + 1), [])

  useEffect(() => {
    if (!signedIn) return
    let live = true
    const read = async () => {
      const r = await webFetch<UpdatesFeed>('/api/stores/notifications/feed')
      if (!live) return
      if (r.ok) {
        setFeed(r.data)
        setError(null)
      } else if (r.status === 401) void refreshSession()
      else setError(r.error.message)
    }
    void read()
    const t = setInterval(() => {
      if (document.visibilityState === 'visible') void read()
    }, POLL_MS)
    const onVisible = () => {
      if (document.visibilityState === 'visible') void read()
    }
    document.addEventListener('visibilitychange', onVisible)
    return () => {
      live = false
      clearInterval(t)
      document.removeEventListener('visibilitychange', onVisible)
    }
  }, [signedIn, feedReads])

  useEffect(() => {
    if (!signedIn) return
    let live = true
    void webFetch<NotificationSettings>('/api/stores/notifications/preferences').then((r) => {
      if (live && r.ok) setSettings(r.data)
    })
    return () => {
      live = false
    }
  }, [signedIn, settingsReads])

  if (session.status === 'loading') return <p className={orders.muted}>Loading…</p>
  if (session.status === 'signed_out') {
    return (
      <SignInPanel
        title="Sign in to see your updates"
        lead="Use the phone number you order and message with. We'll text you a code."
      />
    )
  }

  const change = async (name: PreferenceName, value: boolean) => {
    setSaving(true)
    setSaved(null)
    const r = await webFetch<NotificationSettings>('/api/stores/notifications/preferences', {
      method: 'POST',
      body: { [name]: value, source: 'settings' },
    })
    setSaving(false)
    if (r.ok) {
      setSettings(r.data)
      setSaved('Saved.')
    } else setSaved(r.error.message)
  }

  const markAll = async () => {
    const r = await webFetch<{ unread: number }>('/api/stores/notifications/read', { method: 'POST', body: { all: true } })
    if (r.ok) void readFeed()
  }

  const items = feed?.items ?? []

  return (
    <section className={styles.center} aria-labelledby="updates-title">
      <header className={account.pageHead}>
        <div>
          <h1 id="updates-title">Updates</h1>
          <p>What happened with your orders, and how BROKA tells you.</p>
        </div>
        <p className={orders.muted}>
          Signed in as {session.user.name ?? session.user.phone}.{' '}
          <button type="button" className={orders.linkish} onClick={() => void signOut()}>
            Sign out
          </button>
        </p>
      </header>

      <section className={styles.section} aria-labelledby="feed-title">
        <div className={styles.sectionHead}>
          <h2 id="feed-title" className={styles.sectionTitle}>
            Order updates
          </h2>
          {(feed?.unread ?? 0) > 0 && (
            <button type="button" className={styles.textButton} onClick={() => void markAll()}>
              Mark all read
            </button>
          )}
        </div>
        {error && (
          <p className={orders.error} role="alert">
            {error}
          </p>
        )}
        {!feed && !error && (
          <div aria-busy="true" className={styles.feed}>
            <span className="visually-hidden">Loading your updates…</span>
            {[0, 1, 2].map((i) => (
              <span key={i} className={`skeleton ${orders.orderPlaceholder}`} />
            ))}
          </div>
        )}
        {feed && items.length === 0 && (
          <EmptyState icon="mail" title="No updates yet" testId="no-updates">
            <p>When a store answers an order of yours - or someone orders from your store - it shows here.</p>
          </EmptyState>
        )}
        {items.length > 0 && (
          <ul className={styles.feed} data-testid="updates">
            {items.map((n) => (
              <li key={n.id}>
                <Link
                  href={n.role === 'seller' ? sellerOrderPath(n.order_id) : orderPath(n.order_id)}
                  className={`${styles.feedItem} ${n.read ? '' : styles.feedItemUnread}`}
                  data-testid="update"
                >
                  <span className={styles.dot} aria-hidden="true" />
                  <span>
                    <p className={styles.feedTitle}>
                      {!n.read && <span className="visually-hidden">Unread: </span>}
                      {n.title}
                    </p>
                    <p className={styles.feedBody}>{n.body}</p>
                  </span>
                  <time className={styles.feedTime} dateTime={n.created_at ?? undefined}>
                    {formatWhen(n.created_at)}
                  </time>
                </Link>
              </li>
            ))}
          </ul>
        )}
      </section>

      <section className={styles.section} aria-labelledby="channels-title">
        <h2 id="channels-title" className={styles.sectionTitle}>
          How we tell you
        </h2>
        <NotificationOptIn context="settings" onChange={() => void readSettings()} />
        {settings && (
          <div className={orders.panel} data-testid="sms-preferences">
            <p className={orders.hint}>
              Texts go to {settings.phone ?? 'the number you sign in with'} - the number on your account, never one
              typed into an order. They say what happened and where to look, never what a message says. None are sent
              between {settings.quiet_hours.start} and {settings.quiet_hours.end} Kenya time: they wait for the
              morning.
            </p>
            {SMS_PREFERENCES.map((name) => (
              <PreferenceSwitch key={name} name={name} settings={settings} busy={saving} onChange={change} />
            ))}
            {saved && (
              <p className={orders.hint} role="status">
                {saved}
              </p>
            )}
          </div>
        )}
        {settings && EMAIL_PREFERENCES.some((name) => settings.preferences[name]) && (
          <div className={orders.panel} data-testid="email-preferences">
            <p className={orders.hint}>
              Emails go to the address on your account, once it is verified. Every one has an unsubscribe link.
            </p>
            {EMAIL_PREFERENCES.map((name) => (
              <PreferenceSwitch key={name} name={name} settings={settings} busy={saving} onChange={change} />
            ))}
          </div>
        )}
        {settings && settings.browsers.length > 0 && (
          <div className={orders.panel} data-testid="browsers">
            <p className={styles.toggleLabel}>Browsers with notifications on</p>
            <ul className={styles.browserList}>
              {settings.browsers.map((b) => (
                <li key={b.id}>
                  <span>
                    {b.label}
                    {b.this_session ? ' (this browser)' : ''}
                  </span>
                  <span>{b.last_notified_at ? `Last notified ${formatWhen(b.last_notified_at)}` : 'Not notified yet'}</span>
                </li>
              ))}
            </ul>
            <div>
              <button
                type="button"
                className={styles.secondaryButton}
                disabled={saving}
                onClick={async () => {
                  setSaving(true)
                  await webFetch('/api/stores/push/turn-off', { method: 'POST', body: {} })
                  setSaving(false)
                  void readSettings()
                }}
              >
                Turn off in every browser
              </button>
            </div>
          </div>
        )}
      </section>
      <p className={account.appNote}>The BROKA app shows the same updates, and the same choices apply there.</p>
    </section>
  )
}
