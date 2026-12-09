'use client'

// "Prepare your deal": the step between "I want to use this escrow provider" and
// the provider's own website, in a dialog over the page. It is the web's twin of
// the app's Transaction Preparation screen
// (flutter_app/lib/features/safe_payment/transaction_preparation_screen.dart).
//
// EVERY WAY OF OPENING A PROVIDER COMES THROUGH HERE: the providers in the
// escrow box (the cart, a product page, the store's details), Zeno's "Open
// <provider>" link wherever Zeno is, and the provider on an order. Nothing in the
// site links straight to a provider's own address any more; the one link that
// does is "Continue to provider" below, and it appears only after the person has
// chosen a side and checked the details.
//
// The dialog shows the provider and what IT needs of the other party (full name,
// phone, email: Required, Optional, Not needed, or Not documented), asks which
// side of the deal the person is on, and helps them get the details: from a
// contact (only where the browser has a contact picker, one contact, only when
// pressed), by asking the other person through the share sheet (it sends nothing
// itself; where there is no share sheet the message is copied), or typed. They
// can be copied whole or field by field, and edited.
//
// PRIVACY. What is typed here is another person's name, phone and email. It lives
// in this component's state and nowhere else: it is not sent to BROKA (this file
// makes no request but the directory one in useProviderPrep, which carries none of
// it), not put in storage, a cookie, the address bar or a log. It reaches the
// clipboard or the share sheet only when a button is pressed. Closing the dialog
// forgets it; opening the provider does not (the dialog stays under the new tab,
// so the details are still here to copy from). BROKA does not look anyone up:
// nothing is read from another BROKA user's account.
//
// WHAT THIS IS NOT. It takes no payment, collects no PIN, OTP or password, and
// does not call a provider verified or guaranteed: it shows the provider's review
// label as the API words it.
import {
  type FormEvent,
  type MouseEvent,
  type ReactNode,
  useCallback,
  useEffect,
  useId,
  useRef,
  useState,
} from 'react'
import { createPortal } from 'react-dom'

import {
  contactPickerSupported,
  ContactPickerError,
  copyText,
  pickContact,
  shareText,
} from '@/lib/device-actions'
import {
  type EscrowDirectory,
  type EscrowProvider,
  isOfficialUrl,
  readDirectory,
  REQUIRED_NOTICE,
  siteOf,
} from '@/lib/escrow-providers'
import {
  checkDetails,
  copyAllText,
  countryByDialCode,
  DEFAULT_COUNTRY,
  type DetailProblems,
  emailProblem,
  FIELD_LABEL,
  isEmptyDetails,
  otherParty,
  parsePhone,
  PHONE_COUNTRIES,
  type PreparedDetails,
  registrationSummary,
  REQUIREMENT_LABEL,
  requestMessage,
  ROLES,
  roleChoiceLabel,
  tidyName,
  type TransactionRole,
} from '@/lib/transaction-prep'
import { webFetch } from '@/lib/web-api'
import { CANNOT_CONFIRM, type GuideLink, resolveGuideLink } from '@/lib/zeno-guide'

import { Icon } from './Icon'
import styles from './TransactionPrep.module.css'

/** This site's route for the provider list, asked when a Zeno link is followed on a page that has none. */
export const DIRECTORY_PATH = '/api/stores/escrow-providers'

const FOCUSABLE = 'a[href], button:not([disabled]), input:not([disabled]), select:not([disabled]), textarea:not([disabled])'

const cap = (word: string) => word.charAt(0).toUpperCase() + word.slice(1)

export interface TransactionPrepProps {
  provider: EscrowProvider
  /** The side the person is already known to be on (Zeno established it); null to ask. */
  role?: TransactionRole | null
  /** The words BROKA must show with any provider. */
  disclaimer?: string
  onClose: () => void
}

export function TransactionPrep({ provider, role: initialRole = null, disclaimer = REQUIRED_NOTICE, onClose }: TransactionPrepProps) {
  const { setup } = provider
  const ids = { title: useId(), name: useId(), phone: useId(), email: useId(), roleProblem: useId() }
  const dialogRef = useRef<HTMLElement>(null)
  const bodyRef = useRef<HTMLDivElement>(null)
  const closeRef = useRef<HTMLButtonElement>(null)
  const rolesRef = useRef<HTMLFieldSetElement>(null)
  const nameRef = useRef<HTMLInputElement>(null)
  const phoneRef = useRef<HTMLInputElement>(null)
  const emailRef = useRef<HTMLInputElement>(null)
  // What had the focus when this opened, to give it back on close.
  const [opener] = useState(() => (typeof document === 'undefined' ? null : document.activeElement))
  // The key listener below is added once; it closes through the latest onClose.
  const onCloseRef = useRef(onClose)
  useEffect(() => {
    onCloseRef.current = onClose
  })

  const [role, setRole] = useState<TransactionRole | null>(initialRole)
  const [roleProblem, setRoleProblem] = useState<string | null>(null)
  const [fullName, setFullName] = useState('')
  const [phone, setPhone] = useState('')
  const [email, setEmail] = useState('')
  const [dialCode, setDialCode] = useState(DEFAULT_COUNTRY.dialCode)
  const [problems, setProblems] = useState<DetailProblems>({})
  /** Non-null once the details have been checked: the summary and the way on. */
  const [details, setDetails] = useState<PreparedDetails | null>(null)
  const [status, setStatus] = useState('')
  const [contactMessage, setContactMessage] = useState<string | null>(null)
  const [picking, setPicking] = useState(false)

  const country = countryByDialCode(dialCode)
  const message = requestMessage({ providerName: provider.name, setup })
  const official = isOfficialUrl(provider.url, provider.domain)
  const other = role ? otherParty(role) : null
  const who = other ? `the ${other}'s` : 'their'
  const canPick = contactPickerSupported()

  // The dialog: focus in, the page behind it still, Escape and Tab kept inside.
  useEffect(() => {
    closeRef.current?.focus()
    const overflow = document.body.style.overflow
    document.body.style.overflow = 'hidden'
    // In the capture phase on the window, so Escape closes THIS dialog and not
    // also Zeno's panel underneath it (which listens on the document).
    const onKey = (e: KeyboardEvent) => {
      if (e.key === 'Escape') {
        e.stopImmediatePropagation()
        e.preventDefault()
        onCloseRef.current()
        return
      }
      if (e.key !== 'Tab') return
      const items = [...(dialogRef.current?.querySelectorAll<HTMLElement>(FOCUSABLE) ?? [])]
      if (items.length === 0) {
        e.preventDefault()
        return
      }
      const first = items[0]!
      const last = items[items.length - 1]!
      const active = document.activeElement
      if (!dialogRef.current?.contains(active)) {
        e.preventDefault()
        first.focus()
      } else if (e.shiftKey && active === first) {
        e.preventDefault()
        last.focus()
      } else if (!e.shiftKey && active === last) {
        e.preventDefault()
        first.focus()
      }
    }
    window.addEventListener('keydown', onKey, true)
    return () => {
      window.removeEventListener('keydown', onKey, true)
      document.body.style.overflow = overflow
      if (opener instanceof HTMLElement && opener.isConnected) opener.focus()
    }
  }, [opener])

  const toTop = () => {
    if (bodyRef.current) bodyRef.current.scrollTop = 0
  }

  const chooseRole = (next: TransactionRole) => {
    setRole(next)
    setRoleProblem(null)
  }

  const review = () => {
    const check = checkDetails({ fullName, phone, email, setup, country })
    const noRole = role === null
    setProblems(check.problems)
    setRoleProblem(noRole ? "Choose whether you're buying or selling." : null)
    if (check.ok && !noRole) {
      setDetails(check.details)
      setStatus('')
      toTop()
      return
    }
    // A failed Review must show what failed: the side is above the form, so
    // go there; otherwise put the cursor in the first field to fix.
    if (noRole) {
      toTop()
      rolesRef.current?.querySelector<HTMLInputElement>('input')?.focus()
    } else if (check.problems.fullName) nameRef.current?.focus()
    else if (check.problems.phone) phoneRef.current?.focus()
    else if (check.problems.email) emailRef.current?.focus()
  }

  const edit = () => {
    setDetails(null)
    setStatus('')
    toTop()
  }

  const submit = (e: FormEvent) => {
    e.preventDefault()
    review()
  }

  /** "Enter manually": the form is below; put the cursor in it. */
  const enterManually = () => {
    setContactMessage(null)
    nameRef.current?.focus()
  }

  /** "Select contact": the browser's own picker hands over ONE contact. Closing it changes nothing. */
  const selectContact = async () => {
    if (picking) return
    setPicking(true)
    setContactMessage(null)
    try {
      const picked = await pickContact({ email: setup.email !== 'not_required' })
      if (!picked) return
      const number = picked.phones.find((p) => parsePhone(p, country).phone) ?? picked.phones[0]
      if (number) setPhone(number)
      const address = picked.emails.find((a) => !emailProblem(a)) ?? picked.emails[0]
      if (address) setEmail(address)
      // The contact's name fills an empty name, never one already typed.
      const name = picked.name ? tidyName(picked.name) : ''
      if (name) setFullName((current) => (tidyName(current) === '' ? name : current))
      setProblems((current) => {
        const next = { ...current }
        if (number) delete next.phone
        if (address) delete next.email
        return next
      })
      if (!number) setContactMessage("That contact has no phone number. Choose another, or type it.")
    } catch (e) {
      const problem = e instanceof ContactPickerError ? e.problem : 'failed'
      setContactMessage(
        problem === 'unavailable'
          ? "This browser can't open your contacts from here. Type the details instead, or use Request details."
          : problem === 'denied'
            ? "Your contacts couldn't be opened. You can still type the details or use Request details."
            : "That contact couldn't be read. Try again, type the details, or use Request details.",
      )
    } finally {
      setPicking(false)
    }
  }

  const copy = async (what: string, value: string) => {
    const copied = await copyText(value)
    setStatus(copied ? `${what} copied` : "Couldn't copy. Select the text and copy it by hand.")
  }

  /** "Request details": the system share sheet with a message asking the other person. Nothing is sent from here. */
  const requestDetails = async () => {
    const outcome = await shareText(message)
    if (outcome === 'unavailable' || outcome === 'failed') {
      const copied = await copyText(message)
      setStatus(
        copied
          ? 'Message copied. Paste it into WhatsApp or SMS and send it yourself.'
          : "Couldn't open the share sheet or copy the message. Open \u201cSee the message\u201d, select it and copy it by hand.",
      )
    }
  }

  /** The address is checked again at the moment of opening: it must still be https on this provider's own domain. */
  const onContinue = (e: MouseEvent<HTMLAnchorElement>) => {
    if (!isOfficialUrl(provider.url, provider.domain)) {
      e.preventDefault()
      setStatus(`That address is not ${provider.name}'s own website, so it was not opened.`)
    }
  }

  const problemText = (field: keyof DetailProblems, id: string) =>
    problems[field] ? (
      <p id={`${id}-problem`} className={styles.problem} role="alert">
        {problems[field]}
      </p>
    ) : null

  const fieldProps = (field: 'fullName' | 'phone' | 'email', id: string) => ({
    id,
    'aria-invalid': problems[field] ? true : undefined,
    'aria-required': setup[field] === 'required' ? true : undefined,
    'aria-describedby': [`${id}-requirement`, problems[field] ? `${id}-problem` : null].filter(Boolean).join(' '),
    autoComplete: 'off',
    autoCorrect: 'off',
    spellCheck: false,
    maxLength: 120,
    className: styles.input,
  })

  const fieldHead = (label: string, id: string, field: 'fullName' | 'phone' | 'email', testId: string) => (
    <div className={styles.fieldHead}>
      <label htmlFor={id}>{label}</label>
      <span id={`${id}-requirement`} className={styles.badge} data-requirement={setup[field]} data-testid={testId}>
        {REQUIREMENT_LABEL[setup[field]]}
      </span>
    </div>
  )

  const notes =
    setup.notes.length > 0 ? (
      <section className={styles.card} data-testid="prep-notes" aria-label="Good to know">
        <h3>Good to know</h3>
        <ul className={styles.notes}>
          {setup.notes.map((n) => (
            <li key={n}>{n}</li>
          ))}
        </ul>
      </section>
    ) : null

  const panel = (
    <div className={styles.scrim}>
      <section
        ref={dialogRef}
        className={styles.panel}
        role="dialog"
        aria-modal="true"
        aria-labelledby={ids.title}
        data-testid="prep-modal"
      >
        <header className={styles.head}>
          <div className={styles.headText}>
            <h2 id={ids.title}>Prepare your deal</h2>
            <p>Before you open {provider.name}</p>
          </div>
          <button ref={closeRef} type="button" className={styles.close} onClick={onClose} aria-label="Close">
            <Icon name="close" size={18} />
          </button>
        </header>

        <div ref={bodyRef} className={styles.body}>
          {/* Who and where: the provider this is about. */}
          <section className={`${styles.card} ${styles.provider}`} data-testid="prep-provider" aria-label="The provider">
            <h3 data-testid="prep-provider-name">{provider.name}</h3>
            <p className={styles.site} data-testid="prep-provider-site">
              {siteOf(provider.url)}
            </p>
            {provider.reviewLabel && (
              <p className={styles.providerLine} data-testid="prep-review-label">
                <strong>{provider.reviewLabel}</strong>
              </p>
            )}
            <p className={styles.providerLine} data-testid="prep-registration">
              {registrationSummary(setup, provider.registrationRequired)}
            </p>
            {provider.notToBeConfusedWith && (
              <p className={styles.caution} data-testid="prep-caution">
                <Icon name="alert" size={15} /> {provider.notToBeConfusedWith}
              </p>
            )}
          </section>

          {/* Which side of the deal. */}
          <fieldset
            ref={rolesRef}
            className={styles.card}
            data-testid="prep-role"
            aria-describedby={roleProblem ? ids.roleProblem : undefined}
            style={{ minInlineSize: 0 }}
          >
            <legend>Your side of the deal</legend>
            <p className={styles.hint} data-testid="prep-role-hint">
              {other
                ? `You'll prepare the ${other}'s details.`
                : "Say whether you're buying or selling, so the details are the right person's."}
            </p>
            <div className={styles.roles}>
              {ROLES.map((r) => (
                <label key={r}>
                  <input type="radio" name="prep-role" value={r} checked={role === r} onChange={() => chooseRole(r)} />
                  {roleChoiceLabel(r)}
                </label>
              ))}
            </div>
            {roleProblem && (
              <p id={ids.roleProblem} className={styles.problem} role="alert" data-testid="prep-role-problem">
                {roleProblem}
              </p>
            )}
          </fieldset>

          {details === null ? (
            <>
              {/* Step 1: get the details. */}
              <section className={styles.card} data-testid="prep-ways" aria-label="Get the details">
                <h3>Get {who} details</h3>
                <p className={styles.hint}>Choose the easiest way. Nothing is sent for you.</p>
                <div className={styles.ways}>
                  {canPick && (
                    <button
                      type="button"
                      className={styles.way}
                      onClick={selectContact}
                      aria-disabled={picking || undefined}
                      data-testid="prep-pick-contact"
                    >
                      <Icon name="phone" size={16} /> Select contact
                    </button>
                  )}
                  <button type="button" className={styles.way} onClick={requestDetails} data-testid="prep-request">
                    <Icon name="share" size={16} /> Request details
                  </button>
                  <button type="button" className={styles.way} onClick={enterManually} data-testid="prep-manual">
                    Enter manually
                  </button>
                </div>
                {contactMessage && (
                  <p className={styles.message} role="status" data-testid="prep-contact-message">
                    {contactMessage}
                  </p>
                )}
                <details className={styles.requestText}>
                  <summary>See the message</summary>
                  <pre data-testid="prep-message">{message}</pre>
                  <button type="button" className={styles.small} onClick={() => void copy('Message', message)} data-testid="prep-copy-message">
                    Copy the request message
                  </button>
                </details>
              </section>

              <form className={styles.card} data-testid="prep-form" onSubmit={submit} noValidate aria-label={`${cap(who)} details`}>
                <h3>{cap(who)} details</h3>
                <p className={styles.hint} data-testid="prep-verified-note">
                  {setup.verifiedByBroka
                    ? `What ${provider.name} needs, as BROKA has checked it.`
                    : `What ${provider.name} says it needs. BROKA hasn't verified this yet.`}
                </p>

                <div className={styles.field}>
                  {fieldHead(FIELD_LABEL.fullName, ids.name, 'fullName', 'prep-req-name')}
                  <input
                    {...fieldProps('fullName', ids.name)}
                    ref={nameRef}
                    name="counterparty-name"
                    type="text"
                    autoCapitalize="words"
                    placeholder="e.g. Jane Wanjiku"
                    value={fullName}
                    onChange={(e) => setFullName(e.target.value)}
                  />
                  {problemText('fullName', ids.name)}
                </div>

                <div className={styles.field}>
                  {fieldHead(FIELD_LABEL.phone, ids.phone, 'phone', 'prep-req-phone')}
                  <div className={styles.phoneRow}>
                    <select
                      className={styles.select}
                      aria-label="Country code"
                      value={dialCode}
                      onChange={(e) => setDialCode(e.target.value)}
                      data-testid="prep-phone-country"
                    >
                      {PHONE_COUNTRIES.map((c) => (
                        <option key={c.dialCode} value={c.dialCode}>
                          {c.name} {c.dialCode}
                        </option>
                      ))}
                    </select>
                    <input
                      {...fieldProps('phone', ids.phone)}
                      ref={phoneRef}
                      name="counterparty-phone"
                      type="tel"
                      inputMode="tel"
                      placeholder={country.dialCode === '+254' ? '0712 345 678' : 'Their number'}
                      value={phone}
                      onChange={(e) => setPhone(e.target.value)}
                    />
                  </div>
                  {problemText('phone', ids.phone)}
                </div>

                <div className={styles.field}>
                  {fieldHead(FIELD_LABEL.email, ids.email, 'email', 'prep-req-email')}
                  <input
                    {...fieldProps('email', ids.email)}
                    ref={emailRef}
                    name="counterparty-email"
                    type="email"
                    inputMode="email"
                    autoCapitalize="none"
                    placeholder="name@example.com"
                    value={email}
                    onChange={(e) => setEmail(e.target.value)}
                  />
                  {problemText('email', ids.email)}
                </div>

                <button type="submit" className={styles.primary} data-testid="prep-review">
                  Review details
                </button>
              </form>
              {notes}
            </>
          ) : (
            <>
              {/* Step 2: ready. */}
              <section className={styles.card} data-testid="prep-summary" aria-label="The details as they will be used">
                <h3>{role ? `${cap(otherParty(role))}'s details` : 'Their details'}</h3>
                {isEmptyDetails(details) ? (
                  <p className={styles.hint} data-testid="prep-summary-empty">
                    {`No details entered. You can go on, and add them on ${provider.name}'s own website if it asks.`}
                  </p>
                ) : (
                  <dl className={styles.summary}>
                    {details.fullName && (
                      <SummaryRow label="Full name" value={details.fullName} copyLabel="Copy name" testId="prep-copy-name" onCopy={() => void copy('Name', details.fullName)} />
                    )}
                    {details.phone && (
                      <SummaryRow
                        label="Phone"
                        value={details.phone.display}
                        copyLabel="Copy phone"
                        testId="prep-copy-phone"
                        onCopy={() => void copy('Phone', details.phone!.copy)}
                      />
                    )}
                    {details.email && (
                      <SummaryRow label="Email" value={details.email} copyLabel="Copy email" testId="prep-copy-email" onCopy={() => void copy('Email', details.email)} />
                    )}
                  </dl>
                )}
                <div className={styles.pair}>
                  {!isEmptyDetails(details) && (
                    <button type="button" className={styles.way} onClick={() => void copy('Details', copyAllText(details))} data-testid="prep-copy-all">
                      Copy all details
                    </button>
                  )}
                  <button type="button" className={styles.way} onClick={edit} data-testid="prep-edit">
                    Edit details
                  </button>
                </div>
              </section>

              <section className={`${styles.card} ${styles.provider}`} data-testid="prep-go" aria-label="Open the provider">
                <h3>Ready to open {provider.name}</h3>
                <p className={styles.hint}>
                  This opens {siteOf(provider.url)} in a new tab. BROKA doesn&rsquo;t take the payment: you set the deal up on{' '}
                  {provider.name}&rsquo;s own website, and your details stay here to copy from.
                </p>
                {official ? (
                  <a
                    className={styles.go}
                    href={provider.url}
                    target="_blank"
                    rel="noopener noreferrer nofollow"
                    onClick={onContinue}
                    data-testid="prep-continue"
                  >
                    Continue to provider <Icon name="arrow" size={17} />
                  </a>
                ) : (
                  <p className={styles.message} role="alert" data-testid="prep-not-official">
                    That address is not {provider.name}&rsquo;s own website, so it can&rsquo;t be opened from here.
                  </p>
                )}
              </section>
              {notes}
            </>
          )}

          <p className={styles.status} role="status" aria-live="polite" data-testid="prep-status">
            {status}
          </p>
          <p className={styles.privacy} data-testid="prep-privacy">
            <Icon name="lock" size={16} />
            <span>
              <strong>These details stay in this window.</strong> BROKA doesn&rsquo;t save them, send them anywhere or
              message anyone for you. Never share a PIN, an OTP or a password, and open {provider.name} yourself rather
              than from a link someone sends you.
            </span>
          </p>
          <p className={styles.disclaimer} data-testid="prep-disclaimer">
            {disclaimer}
          </p>
        </div>
      </section>
    </div>
  )

  return createPortal(panel, document.body)
}

function SummaryRow({
  label,
  value,
  copyLabel,
  testId,
  onCopy,
}: {
  label: string
  value: string
  copyLabel: string
  testId: string
  onCopy: () => void
}) {
  return (
    <div className={styles.summaryRow}>
      <div className={styles.summaryText}>
        <dt>{label}</dt>
        <dd>{value}</dd>
      </div>
      <button type="button" className={styles.copy} onClick={onCopy} data-testid={testId} aria-label={`${copyLabel}`}>
        Copy
      </button>
    </div>
  )
}

export interface ProviderPrep {
  /** Opens the preparation step for [provider], on [role]'s side when it is known. */
  open: (provider: EscrowProvider, role?: TransactionRole | null) => void
  /**
   * Zeno's "Open <provider>" link: finds the provider it names in the list,
   * checks that the id, the address and the domain agree, and opens the
   * preparation step - or answers why it did not (a sentence to show). With no
   * list given, the list is asked for now; if it cannot be read, nothing opens.
   */
  openLink: (link: GuideLink) => Promise<string | null>
  /** Render this once, anywhere in the host. */
  modal: ReactNode
}

/**
 * The preparation step for a host: [directory] is the list the page already
 * has (the escrow box's, the order page's); a host without one passes none and
 * the list is fetched only if a Zeno link is followed.
 */
export function useProviderPrep(directory?: EscrowDirectory): ProviderPrep {
  const [shown, setShown] = useState<{ provider: EscrowProvider; role: TransactionRole | null; disclaimer: string } | null>(null)
  const disclaimer = directory?.disclaimer ?? REQUIRED_NOTICE

  const open = useCallback(
    (provider: EscrowProvider, role: TransactionRole | null = null) => setShown({ provider, role, disclaimer }),
    [disclaimer],
  )

  const openLink = useCallback(
    async (link: GuideLink): Promise<string | null> => {
      let known: EscrowDirectory | null = directory && directory.providers.length > 0 ? directory : null
      if (!known) {
        // Not kept between links: a provider suspended a minute ago must not open from an older copy.
        const r = await webFetch<unknown>(DIRECTORY_PATH)
        known = r.ok ? readDirectory(r.data) : null
      }
      if (!known || known.providers.length === 0) return CANNOT_CONFIRM
      const found = resolveGuideLink(known.providers, link)
      if (!found.ok) return found.message
      setShown({ provider: found.provider, role: link.role, disclaimer: known.disclaimer })
      return null
    },
    [directory],
  )

  const modal = shown ? (
    <TransactionPrep
      key={shown.provider.id}
      provider={shown.provider}
      role={shown.role}
      disclaimer={shown.disclaimer}
      onClose={() => setShown(null)}
    />
  ) : null

  return { open, openLink, modal }
}
