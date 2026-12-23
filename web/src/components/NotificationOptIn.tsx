'use client'

// "Enable order and message notifications": the one place the website asks
// for browser notifications - and only when the person presses the button.
// Loading a page never asks (lib/push-client.ts): the card says what they
// would get first, and the browser's own permission question comes after
// the press.
//
// Where it shows: after an order is sent (the order page), beside a
// conversation, and on the account's notification settings. Outside the
// settings it stays out of the way - it is not shown where it can't help
// (this browser can't do it, BROKA hasn't switched it on, the person said
// no), and "Not now" hides it for a fortnight.
import { useCallback, useEffect, useState } from 'react'

import { disablePush, enablePush, pushState, type PushState } from '@/lib/push-client'
import { usePwaInstall } from '@/lib/pwa-install'
import { useSession } from '@/lib/session-client'

import { Icon } from './Icon'
import styles from './notifications.module.css'

export type OptInContext = 'order' | 'messages' | 'store' | 'settings'

const SNOOZE_KEY = 'broka_push_snoozed_until'
const SNOOZE_DAYS = 14

function snoozed(): boolean {
  try {
    return Number(localStorage.getItem(SNOOZE_KEY) || 0) > Date.now()
  } catch {
    return false
  }
}

function snooze() {
  try {
    localStorage.setItem(SNOOZE_KEY, String(Date.now() + SNOOZE_DAYS * 86_400_000))
  } catch {
    // Private mode: hidden on this page only.
  }
}

const BENEFIT: Record<OptInContext, string> = {
  order: 'Get a notification when the store answers this order, and at every step after - even with this page closed.',
  messages: 'Get a notification when the store replies - even with this page closed.',
  store: 'Get a notification the moment a customer orders from your store or writes to it - even with this page closed.',
  settings:
    'A notification in this browser when a store answers your order or replies to you - and, for your own store, when a customer orders or writes.',
}

export function NotificationOptIn({ context, onChange }: { context: OptInContext; onChange?: (state: PushState) => void }) {
  const session = useSession()
  const userId = session.status === 'signed_in' ? session.user.id : null
  const [state, setState] = useState<PushState | null>(null)
  const [busy, setBusy] = useState(false)
  const [message, setMessage] = useState<string | null>(null)
  const [hidden, setHidden] = useState(false)
  // Turned on with this card just now: it says so, rather than vanishing.
  const [justEnabled, setJustEnabled] = useState(false)
  // Android Chrome's install prompt (lib/pwa-install). False everywhere else
  // and once installed: this card only ever shows the button after the buyer
  // is already interacting with the site (EnquiryThread, orders, settings).
  const { canInstall, promptInstall } = usePwaInstall()
  const [installing, setInstalling] = useState(false)

  useEffect(() => {
    if (!userId) return
    let live = true
    // Reads what is already true. Asks the person nothing.
    void pushState(userId).then((s) => {
      if (!live) return
      if (context !== 'settings' && snoozed()) setHidden(true)
      setState(s)
    })
    return () => {
      live = false
    }
  }, [userId, context])

  const update = useCallback(
    (next: PushState) => {
      setState(next)
      onChange?.(next)
    },
    [onChange],
  )

  if (!userId || state === null || hidden) return null

  const inSettings = context === 'settings'

  // One tap adds BROKA to the Home Screen. A plain bordered button with no
  // shadow or transform transition, so it stays compositor-friendly over the
  // constellation backdrop.
  const installButton = canInstall ? (
    <button
      type="button"
      className={styles.installButton}
      data-testid="pwa-install"
      disabled={installing}
      onClick={async () => {
        setInstalling(true)
        await promptInstall()
        setInstalling(false)
      }}
    >
      <Icon name="home" size={16} /> Add BROKA to Home Screen
    </button>
  ) : null

  if (state === 'enabled') {
    if (!inSettings) {
      if (justEnabled) {
        return (
          <div className={styles.installStack}>
            <p className={styles.optInDone} role="status" data-testid="push-enabled">
              <Icon name="check" size={16} /> Notifications are on. We&apos;ll let you know when there&apos;s news.
            </p>
            {installButton}
          </div>
        )
      }
      if (!installButton) return null
      return <div className={styles.optInActions}>{installButton}</div>
    }
    return (
      <section className={styles.optIn} aria-labelledby="push-title" data-testid="push-enabled">
        <div className={styles.optInHead}>
          <span className={styles.optInIcon} aria-hidden="true">
            <Icon name="check" size={20} />
          </span>
          <div>
            <h2 id="push-title" className={styles.optInTitle}>
              Notifications are on in this browser
            </h2>
            <p className={styles.optInText}>Only about your own orders and conversations. Never adverts.</p>
          </div>
        </div>
        <div className={styles.optInActions}>
          <button
            type="button"
            className={styles.secondaryButton}
            disabled={busy}
            onClick={async () => {
              setBusy(true)
              await disablePush()
              setBusy(false)
              update('default')
            }}
          >
            Turn off in this browser
          </button>
          {installButton}
        </div>
      </section>
    )
  }

  if (state === 'ios_home_screen') {
    return (
      <section className={styles.optIn} aria-labelledby="push-title" data-testid="push-ios">
        <div className={styles.optInHead}>
          <span className={styles.optInIcon} aria-hidden="true">
            <Icon name="phone" size={20} />
          </span>
          <div>
            <h2 id="push-title" className={styles.optInTitle}>
              Get order and message notifications on your iPhone or iPad
            </h2>
            <p className={styles.optInText}>{BENEFIT[context]}</p>
          </div>
        </div>
        <ol className={styles.steps}>
          <li>
            Tap <strong>Share</strong> <Icon name="share" size={15} /> at the bottom of Safari.
          </li>
          <li>
            Choose <strong>Add to Home Screen</strong>, then <strong>Add</strong>.
          </li>
          <li>Open BROKA from your Home Screen and turn notifications on there.</li>
        </ol>
        <p className={styles.optInNote}>Apple only shows website notifications for sites on the Home Screen (iOS 16.4 or later).</p>
        {!inSettings && (
          <button type="button" className={styles.textButton} onClick={() => (snooze(), setHidden(true))}>
            Not now
          </button>
        )}
      </section>
    )
  }

  if (state === 'unsupported' || state === 'unavailable' || state === 'denied') {
    // Elsewhere it is not shown at all - unless the person just pressed the
    // button here and needs to know why nothing came of it, or install is
    // available while notifications are not.
    if (!inSettings && !message && !installButton) return null
    const text =
      state === 'denied'
        ? 'Notifications are blocked for BROKA in this browser. To turn them on, allow notifications for this site in the browser’s site settings, then come back here.'
        : state === 'unavailable'
          ? 'Browser notifications aren’t available yet. We still text you the important updates below.'
          : 'This browser can’t show notifications from websites. We still text you the important updates below.'
    const showText = inSettings || Boolean(message)
    return (
      <section
        className={styles.optIn}
        aria-labelledby={showText ? 'push-title' : undefined}
        aria-label={showText ? undefined : 'Add BROKA to your Home Screen'}
        data-testid={`push-${state}`}
      >
        {showText && (
          <>
            <h2 id="push-title" className={styles.optInTitle}>
              Browser notifications
            </h2>
            <p className={styles.optInText}>{text}</p>
          </>
        )}
        {installButton && <div className={styles.optInActions}>{installButton}</div>}
      </section>
    )
  }

  return (
    <section className={styles.optIn} aria-labelledby="push-title" data-testid="push-offer">
      <div className={styles.optInHead}>
        <span className={styles.optInIcon} aria-hidden="true">
          <Icon name="mail" size={20} />
        </span>
        <div>
          <h2 id="push-title" className={styles.optInTitle}>
            Notifications in this browser
          </h2>
          <p className={styles.optInText}>{BENEFIT[context]}</p>
          <p className={styles.optInNote}>
            Only about your own orders and conversations - never adverts, never what a message says. Your browser asks
            you to allow them next; you can turn them off any time.
          </p>
        </div>
      </div>
      {message && (
        <p className={styles.optInError} role="alert">
          {message}
        </p>
      )}
      <div className={styles.optInActions}>
        <button
          type="button"
          className={styles.primaryButton}
          disabled={busy}
          onClick={async () => {
            setBusy(true)
            setMessage(null)
            const r = await enablePush(userId)
            setBusy(false)
            if (r.ok) {
              setJustEnabled(true)
              update('enabled')
            } else {
              setMessage(r.message)
              update(r.state)
            }
          }}
        >
          {busy ? 'Waiting for your browser…' : 'Enable order and message notifications'}
        </button>
        {installButton}
        {!inSettings && (
          <button type="button" className={styles.textButton} onClick={() => (snooze(), setHidden(true))}>
            Not now
          </button>
        )}
      </div>
    </section>
  )
}
