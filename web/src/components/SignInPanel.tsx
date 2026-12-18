'use client'

// Signing in on the website with an SMS code - no app, no password. An
// existing BROKA account is signed in once the code checks out; a new
// number gives a name and accepts the Terms (the same declarations the
// app's sign-up records) and continues as a guest: their own orders and
// store messages, no BROKA account (backend api/core/guest_scope.py). The
// session is kept by this site's server in httpOnly cookies
// (lib/session.ts); this component never sees a token, and one session
// serves the checkout and the messages alike - no second code.
import Link from 'next/link'
import { type FormEvent, useEffect, useRef, useState } from 'react'

import { privacyPath, termsPath } from '@/lib/legal'
import { setSignedIn, type SessionUser } from '@/lib/session-client'
import { webFetch } from '@/lib/web-api'

import styles from './orders.module.css'

type Step = 'phone' | 'code' | 'account'

/** What the WebOTP API resolves with (not yet in TypeScript's DOM types). */
interface OtpCredentialLike {
  code?: string
}

/**
 * The code from the text itself, where the browser can read it: Chrome on
 * Android matches the text's last line ("@broka.co.ke #123456", added by the
 * API to storefront codes) to this site and offers it with one tap. Anywhere
 * else this resolves to nothing and the field's autocomplete="one-time-code"
 * lets the keyboard suggest the code instead.
 */
function readTextedCode(signal: AbortSignal): Promise<string | null> {
  if (typeof window === 'undefined' || !('OTPCredential' in window) || !navigator.credentials?.get) {
    return Promise.resolve(null)
  }
  return navigator.credentials
    .get({ otp: { transport: ['sms'] }, signal } as CredentialRequestOptions)
    .then((credential) => {
      const code = (credential as OtpCredentialLike | null)?.code ?? ''
      return /^\d{4,8}$/.test(code) ? code : null
    })
    // Dismissed, timed out, aborted, or the text never came: typed by hand.
    .catch(() => null)
}

export function SignInPanel({
  title = 'Sign in to continue',
  lead = "We'll text you a code. No app or password needed.",
  onSignedIn,
  codeInputVariant = 'segmented',
}: {
  title?: string
  lead?: string
  onSignedIn?: (user: SessionUser) => void
  codeInputVariant?: 'standard' | 'segmented'
}) {
  const [step, setStep] = useState<Step>('phone')
  const [phone, setPhone] = useState('')
  const [code, setCode] = useState('')
  const [name, setName] = useState('')
  const [adult, setAdult] = useState(false)
  const [terms, setTerms] = useState(false)
  const [privacy, setPrivacy] = useState(false)
  const [busy, setBusy] = useState(false)
  const [error, setError] = useState<string | null>(null)
  const [devCode, setDevCode] = useState<string | null>(null)
  const [isNew, setIsNew] = useState(false)

  const done = (user: SessionUser) => {
    setSignedIn(user)
    onSignedIn?.(user)
  }

  const sendCode = async (e?: FormEvent) => {
    e?.preventDefault()
    if (busy) return
    setBusy(true)
    setError(null)
    const r = await webFetch<{ account_exists: boolean; debug_code?: string }>('/api/stores/session/code', {
      method: 'POST',
      body: { phone },
    })
    setBusy(false)
    if (!r.ok) return setError(r.error.message)
    setIsNew(!r.data.account_exists)
    setDevCode(r.data.debug_code ?? null)
    setCode('')
    setStep('code')
  }

  const checkCode = async (value: string) => {
    if (busy) return
    setBusy(true)
    setError(null)
    const r = await webFetch<{ signed_in: boolean; needs_account?: boolean; user?: SessionUser }>(
      '/api/stores/session/verify',
      { method: 'POST', body: { phone, code: value } },
    )
    setBusy(false)
    if (!r.ok) return setError(r.error.message)
    if (r.data.signed_in && r.data.user) return done(r.data.user)
    if (r.data.needs_account) setStep('account')
  }

  const verify = async (e: FormEvent) => {
    e.preventDefault()
    await checkCode(code)
  }

  // The latest checkCode, for the browser's answer below, which can arrive
  // long after the render that asked for it.
  const checkLatest = useRef(checkCode)
  useEffect(() => {
    checkLatest.current = checkCode
  })

  // While the code step is open, ask the browser for the texted code; when
  // it has one, fill it in and check it - the buyer taps nothing else.
  useEffect(() => {
    if (step !== 'code') return
    const ac = new AbortController()
    void readTextedCode(ac.signal).then((texted) => {
      if (!texted || ac.signal.aborted) return
      setCode(texted)
      void checkLatest.current(texted)
    })
    return () => ac.abort()
  }, [step])

  const continueAsGuest = async (e: FormEvent) => {
    e.preventDefault()
    if (busy) return
    if (!adult || !terms || !privacy) return setError('Tick all three boxes to continue.')
    setBusy(true)
    setError(null)
    const r = await webFetch<{ signed_in: boolean; user?: SessionUser }>('/api/stores/session/account', {
      method: 'POST',
      body: { name, age_confirmed: adult, terms_accepted: terms, privacy_acknowledged: privacy },
    })
    setBusy(false)
    if (!r.ok) {
      if (r.error.code === 'PHONE_NOT_VERIFIED') setStep('phone')
      return setError(r.error.message)
    }
    if (r.data.user) done(r.data.user)
  }

  return (
    <section className={styles.panel} aria-labelledby="sign-in-title" data-testid="sign-in">
      <h2 id="sign-in-title" className={styles.panelTitle}>
        {step === 'account' ? 'Continue as a guest' : step === 'code' && codeInputVariant === 'segmented' ? 'Enter the code' : title}
      </h2>
      {step === 'phone' && (
        <form onSubmit={sendCode} className={styles.field} noValidate>
          <p className={styles.muted}>{lead}</p>
          <label htmlFor="sign-in-phone">Phone number</label>
          <input
            id="sign-in-phone"
            className={styles.input}
            type="tel"
            inputMode="tel"
            autoComplete="tel"
            placeholder="0712 345 678"
            value={phone}
            onChange={(e) => setPhone(e.target.value)}
            required
          />
          <button type="submit" className={styles.primary} disabled={busy || phone.trim().length < 9}>
            {busy ? 'Sending…' : 'Send me a code'}
          </button>
        </form>
      )}
      {step === 'code' && (
        <form onSubmit={verify} className={styles.field} noValidate>
          <p className={styles.muted}>
            We sent a code to <strong>{phone}</strong>. {isNew ? "It's your first time on BROKA - welcome." : ''}
          </p>
          {devCode && (
            <p className={styles.devCode} data-testid="dev-code">
              Test environment - your code is {devCode}
            </p>
          )}
          {codeInputVariant === 'segmented' ? (
            <>
              <label htmlFor="sign-in-code" className="visually-hidden">Code</label>
              <div className={styles.otpCells}>
                <div className={styles.otpCellRow} aria-hidden="true">
                  {Array.from({ length: 6 }, (_, index) => (
                    <span
                      key={index}
                      data-testid="otp-cell"
                      className={`${styles.otpCell} ${code[index] ? '' : styles.otpCellEmpty} ${Math.min(code.length, 5) === index ? styles.otpCellActive : ''}`}
                    >
                      {code[index] ?? '–'}
                    </span>
                  ))}
                </div>
                <input
                  id="sign-in-code"
                  className={styles.otpInput}
                  inputMode="numeric"
                  autoComplete="one-time-code"
                  maxLength={6}
                  value={code}
                  onChange={(e) => setCode(e.target.value.replace(/\D/g, '').slice(0, 6))}
                  aria-label="Code"
                  required
                />
              </div>
              <div className={styles.otpActions}>
                <button type="button" className={styles.secondary} onClick={() => setStep('phone')}>
                  Back
                </button>
                <button type="submit" className={styles.primary} disabled={busy || code.length !== 6}>
                  {busy ? 'Checking…' : 'Verify'}
                </button>
              </div>
            </>
          ) : (
            <>
              <label htmlFor="sign-in-code">Code</label>
              <input
                id="sign-in-code"
                className={styles.input}
                inputMode="numeric"
                autoComplete="one-time-code"
                maxLength={8}
                value={code}
                onChange={(e) => setCode(e.target.value.replace(/\D/g, ''))}
                required
              />
              <button type="submit" className={styles.primary} disabled={busy || code.length < 4}>
                {busy ? 'Checking…' : 'Continue'}
              </button>
            </>
          )}
          <p className={styles.hint}>
            {codeInputVariant === 'segmented' ? 'Didn’t get a code? ' : 'Wrong number or no code? '}
            {codeInputVariant !== 'segmented' && <>
              <button type="button" className={styles.linkish} onClick={() => setStep('phone')}>
                Change number
              </button>{' '}
              or{' '}
            </>}
            <button type="button" className={styles.linkish} onClick={() => void sendCode()} disabled={busy}>
              send it again
            </button>
            .
          </p>
        </form>
      )}
      {step === 'account' && (
        <form onSubmit={continueAsGuest} className={styles.field} noValidate>
          <p className={styles.muted}>
            Your number is verified. What should stores call you? No password or BROKA account needed: you can order,
            message stores and follow your orders with this number. Sign up in the BROKA app with it later and your
            orders come with you.
          </p>
          <label htmlFor="sign-in-name">Your name</label>
          <input
            id="sign-in-name"
            className={styles.input}
            autoComplete="name"
            value={name}
            onChange={(e) => setName(e.target.value)}
            maxLength={80}
            required
          />
          <label className={styles.check}>
            <input type="checkbox" checked={adult} onChange={(e) => setAdult(e.target.checked)} />
            <span>I am at least 18 years old.</span>
          </label>
          <label className={styles.check}>
            <input type="checkbox" checked={terms} onChange={(e) => setTerms(e.target.checked)} />
            <span>
              I agree to BROKA&apos;s{' '}
              <Link href={termsPath} target="_blank">
                Terms of Use and Service
              </Link>
              .
            </span>
          </label>
          <label className={styles.check}>
            <input type="checkbox" checked={privacy} onChange={(e) => setPrivacy(e.target.checked)} />
            <span>
              I have read BROKA&apos;s{' '}
              <Link href={privacyPath} target="_blank">
                Privacy Policy
              </Link>
              .
            </span>
          </label>
          <button type="submit" className={styles.primary} disabled={busy || name.trim().length < 2}>
            {busy ? 'Continuing…' : 'Continue'}
          </button>
        </form>
      )}
      {error && (
        <p className={styles.error} role="alert">
          {error}
        </p>
      )}
    </section>
  )
}
