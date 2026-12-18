'use client'

// "Let Zeno guide me, step by step" on the website: Zeno helping a visitor pay
// through an escrow service, in a panel over the page.
//
// SIGNED IN: BROKA's full conversational assistant (POST
// /zeno/assistant/turn through the authenticated /api/stores/zeno/assistant
// proxy). It walks the escrow steps on verified rules, passes every other
// question to the model with the step and provider context, and answers in its
// own words. Every user message carries the conversation history.
//
// ANONYMOUS: the basic guest guide only (POST /zeno/escrow-guide/turn through
// /api/stores/zeno/escrow) - fixed steps, no model - and it is labelled as
// such. It is offered only as an explicit alternative to signing in; the
// panel never pretends the guest guide is the AI assistant.
//
// ZENO'S LINK IS NOT A LINK (2026-12-09). On the step that opens a service, the
// chip under Zeno's reply opens "Prepare your deal" (TransactionPrep.tsx). The
// host passes onOpenProvider when it has the provider list; without one, this
// fetches the list when the chip is pressed. Either way the link opens nothing
// unless its id, its address and its domain agree with the list.
//
// The conversation belongs to the button that opened it, for as long as the
// page is open. "Start over" begins again from the button's own opener.
import Link from 'next/link'
import { type FormEvent, useCallback, useEffect, useId, useRef, useState } from 'react'
import { createPortal } from 'react-dom'

import { refreshSession, type SessionState, useSession } from '@/lib/session-client'
import { webFetch } from '@/lib/web-api'
import {
  ASSISTANT_PATH,
  GUIDE_OPENERS,
  GUIDE_PATH,
  type GuideEntry,
  type GuideLink,
  type GuideTurn,
  guideTurn,
  replyBlocks,
  SEE_SERVICES,
  stepOf,
} from '@/lib/zeno-guide'

import { Icon } from './Icon'
import { SignInPanel } from './SignInPanel'
import { useProviderPrep } from './TransactionPrep'
import styles from './ZenoGuide.module.css'

interface Message {
  id: number
  role: 'user' | 'zeno'
  text: string
  /** Zeno's: what to offer under it while it is the newest. */
  turn?: GuideTurn
}

type GuideMode = 'assistant' | 'guest'

/** The transcript as the API reads it. */
const historyOf = (messages: Message[]): GuideEntry[] =>
  messages.map((m) => ({ role: m.role === 'user' ? 'user' : 'assistant', content: m.text }))

/**
 * Only mounted while the panel is open: asks whether this browser is signed
 * in, so a closed Zeno button on every store page makes no request at all.
 */
function SessionWatcher({ onChange }: { onChange: (state: SessionState) => void }) {
  const session = useSession()
  useEffect(() => {
    onChange(session)
  }, [session, onChange])
  return null
}

function ZenoBubble({ text }: { text: string }) {
  return (
    <div className={styles.zenoRow}>
      <span className={styles.avatar} aria-hidden="true">
        <Icon name="sparkle" size={14} />
      </span>
      <div className={styles.zenoBubble}>
        <span className="visually-hidden">Zeno: </span>
        {replyBlocks(text).map((b, i) =>
          b.kind === 'step' ? (
            <p key={i} className={styles.stepLabel}>
              {b.text}
            </p>
          ) : b.kind === 'list' ? (
            <ul key={i}>
              {b.items.map((item, j) => (
                <li key={j}>{item}</li>
              ))}
            </ul>
          ) : (
            <p key={i}>
              {b.lead && <strong>{b.lead} </strong>}
              {b.text}
            </p>
          ),
        )}
      </div>
    </div>
  )
}

export function ZenoGuide({
  prompt = GUIDE_OPENERS.buying,
  label = 'Let Zeno guide me, step by step',
  variant = 'primary',
  servicesHref,
  className,
  onOpenProvider,
}: {
  /** What the visitor says to Zeno when the panel first opens. */
  prompt?: string
  label?: string
  /** 'primary': the full-width call to action; 'inline': a small pill beside a service. */
  variant?: 'primary' | 'inline'
  /** Where the walkthrough's "See escrow services" goes: the list on this page, or the store's. */
  servicesHref?: string
  className?: string
  /**
   * What the "Open <provider>" chip does: the host opens its preparation step
   * for the provider the link names and answers null, or answers why it did not
   * (a sentence shown under the chip). A host without the provider list passes
   * none, and this asks for the list when the chip is pressed.
   */
  onOpenProvider?: (link: GuideLink) => Promise<string | null> | string | null
}) {
  // Used only when the host passes no onOpenProvider (it holds its own dialog then).
  const ownPrep = useProviderPrep()
  const [linkProblem, setLinkProblem] = useState<string | null>(null)
  const [opening, setOpening] = useState(false)
  const [open, setOpen] = useState(false)
  const [session, setSession] = useState<SessionState>({ status: 'loading' })
  const [guestChosen, setGuestChosen] = useState(false)
  const [authRequired, setAuthRequired] = useState(false)
  const [started, setStarted] = useState(false)
  const [messages, setMessages] = useState<Message[]>([])
  const [pending, setPending] = useState(false)
  const [failed, setFailed] = useState<{ text: string; history: GuideEntry[]; message: string } | null>(null)
  const [draft, setDraft] = useState('')
  const nextId = useRef(1)
  const triggerRef = useRef<HTMLButtonElement>(null)
  const closeRef = useRef<HTMLButtonElement>(null)
  const endRef = useRef<HTMLDivElement>(null)
  const titleId = useId()

  const signedIn = session.status === 'signed_in'
  // A signed-in visitor always gets the assistant; the guest guide is only for
  // someone who is signed out and chose it explicitly.
  const assistantMode = signedIn && !guestChosen
  const needsSignIn = authRequired || (session.status === 'signed_out' && !guestChosen)

  const close = () => setOpen(false)

  /** The chip: open the preparation step for the provider the link names, or say why not. */
  const openLink = async (link: GuideLink) => {
    if (opening) return
    setOpening(true)
    setLinkProblem(null)
    const refusal = await (onOpenProvider ?? ownPrep.openLink)(link)
    setOpening(false)
    setLinkProblem(refusal)
  }

  /** Says [text] to Zeno after [history] (the conversation as it stands). */
  const send = async (
    text: string,
    history: GuideEntry[] = historyOf(messages),
    mode: GuideMode = assistantMode ? 'assistant' : 'guest',
  ) => {
    const said = text.trim().slice(0, 1000)
    if (!said || pending) return
    setFailed(null)
    setLinkProblem(null)
    const mine: Message = { id: nextId.current++, role: 'user', text: said }
    setMessages((m) => [...m, mine])
    setPending(true)
    const path = mode === 'assistant' ? ASSISTANT_PATH : GUIDE_PATH
    const r = await webFetch<GuideTurn>(path, { method: 'POST', body: { message: said, history } })
    setPending(false)
    if (r.ok) {
      const turn = guideTurn(r.data)
      if (turn.reply) {
        setMessages((m) => [...m, { id: nextId.current++, role: 'zeno', text: turn.reply, turn }])
        return
      }
    }
    // Not sent, as far as the conversation goes: what was said comes off it,
    // so the next try sends the same transcript the server would have read.
    setMessages((m) => m.filter((x) => x.id !== mine.id))
    if (mode === 'assistant' && !r.ok && (r.status === 401 || r.error.code === 'SIGNED_OUT')) {
      // Never fall back to the fixed guest guide when the assistant refuses the
      // session: show the storefront's sign-in flow and say so.
      setAuthRequired(true)
      void refreshSession()
      setFailed({ text: said, history, message: 'Sign in to talk with Zeno, then try again.' })
      return
    }
    setFailed({ text: said, history, message: r.ok ? "Zeno didn't answer that. Try again." : r.error.message })
  }

  const start = (mode: GuideMode = assistantMode ? 'assistant' : 'guest') => {
    setStarted(true)
    setMessages([])
    setFailed(null)
    setAuthRequired(false)
    void send(prompt, [], mode)
  }

  const openGuide = () => {
    // The effect above starts the right guide once the session is known;
    // opening it again keeps their place.
    setOpen(true)
  }

  // Start as soon as the panel knows which guide this visitor gets: the
  // assistant once the session says they are signed in, or the guest guide
  // only after they chose it. Deferred a tick so it is not a synchronous
  // state update inside the effect.
  useEffect(() => {
    if (!open || started || pending) return
    const mode: GuideMode | null =
      session.status === 'signed_in' ? 'assistant' : session.status === 'signed_out' && guestChosen ? 'guest' : null
    if (!mode) return
    const timer = setTimeout(() => start(mode), 0)
    return () => clearTimeout(timer)
    // start is stable in behaviour here; the guards above stop it repeating.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [open, started, pending, session.status, guestChosen])

  // A signed-in session ends the guest mode and any sign-in gate.
  const onSession = useCallback((next: SessionState) => {
    setSession(next)
    if (next.status === 'signed_in') {
      setAuthRequired(false)
      setGuestChosen(false)
    }
  }, [])

  useEffect(() => {
    if (!open) return
    const trigger = triggerRef.current
    closeRef.current?.focus()
    const onKey = (e: KeyboardEvent) => {
      if (e.key === 'Escape') setOpen(false)
    }
    const overflow = document.body.style.overflow
    document.body.style.overflow = 'hidden'
    document.addEventListener('keydown', onKey)
    return () => {
      document.removeEventListener('keydown', onKey)
      document.body.style.overflow = overflow
      trigger?.focus()
    }
  }, [open])

  // The newest message in view, as a chat keeps it - also when a mobile
  // keyboard opens and the visible area shrinks.
  useEffect(() => {
    if (!open) return
    const reduce = typeof window.matchMedia === 'function' && window.matchMedia('(prefers-reduced-motion: reduce)').matches
    endRef.current?.scrollIntoView?.({ block: 'end', behavior: reduce ? 'auto' : 'smooth' })
  }, [open, messages, pending, failed])

  useEffect(() => {
    if (!open) return
    const viewport = window.visualViewport
    if (!viewport) return
    const keepNewest = () => endRef.current?.scrollIntoView?.({ block: 'end' })
    viewport.addEventListener('resize', keepNewest)
    return () => viewport.removeEventListener('resize', keepNewest)
  }, [open])

  const onSubmit = (e: FormEvent) => {
    e.preventDefault()
    if (!draft.trim() || pending) return
    void send(draft)
    setDraft('')
  }

  const newest = [...messages].reverse().find((m) => m.role === 'zeno')
  // The last step marker anywhere in the conversation: a natural-language
  // answer carries no marker, and the progress must stay where the visitor is.
  const step = (() => {
    for (let i = messages.length - 1; i >= 0; i--) {
      const m = messages[i]!
      if (m.role !== 'zeno') continue
      const found = stepOf(m.text)
      if (found) return found
    }
    return null
  })()

  const subtitle =
    signedIn ? 'Your BROKA assistant' : guestChosen ? 'Basic guest guide · fixed steps' : 'Sign in to chat with Zeno'

  const panel = (
    <div className={styles.scrim} onClick={close}>
      <section
        className={styles.panel}
        role="dialog"
        aria-modal="true"
        aria-labelledby={titleId}
        data-testid="zeno-guide"
        data-mode={assistantMode ? 'assistant' : 'guest'}
        onClick={(e) => e.stopPropagation()}
      >
        <header className={styles.head}>
          <span className={styles.orb} aria-hidden="true">
            <Icon name="sparkle" size={20} />
          </span>
          <div className={styles.headText}>
            <h2 id={titleId}>Zeno</h2>
            <p data-testid="zeno-guide-subtitle">{subtitle}</p>
          </div>
          <button
            type="button"
            className={styles.headButton}
            onClick={() => start()}
            disabled={pending}
            aria-label="Start over"
          >
            <Icon name="restart" size={18} />
          </button>
          <button ref={closeRef} type="button" className={styles.headButton} onClick={close} aria-label="Close Zeno's guide">
            <Icon name="close" size={18} />
          </button>
        </header>

        {step && !needsSignIn && session.status !== 'loading' && (
          <div className={styles.progress} data-testid="zeno-guide-step">
            <p>
              <span>
                Step {step.number} of {step.total}
              </span>{' '}
              {step.role === 'selling' ? 'Selling' : 'Buying'} with {step.provider}
            </p>
            <ol aria-hidden="true">
              {Array.from({ length: step.total }, (_, i) => (
                <li key={i} data-state={i + 1 < step.number ? 'done' : i + 1 === step.number ? 'now' : 'next'} />
              ))}
            </ol>
          </div>
        )}

        {needsSignIn ? (
          <div className={styles.gate} data-testid="zeno-guide-gate">
            {authRequired && (
              <p className={styles.gateNote} role="alert">
                Your session ended. Sign in to continue with the conversational Zeno.
              </p>
            )}
            <SignInPanel
              title="Sign in to talk with Zeno"
              lead="Ask Zeno your own questions about paying safely with escrow. We'll text you a code."
              onSignedIn={() => setAuthRequired(false)}
            />
            <div className={styles.guestOffer} data-testid="zeno-guest-offer">
              <p>No account? The basic guest guide follows fixed steps. It does not use the AI assistant.</p>
              <button
                type="button"
                className={styles.chip}
                onClick={() => {
                  setAuthRequired(false)
                  setGuestChosen(true)
                }}
                data-testid="zeno-use-guest-guide"
              >
                Use the basic guest guide
              </button>
            </div>
          </div>
        ) : session.status === 'loading' ? (
          <div className={styles.log} data-testid="zeno-guide-loading">
            <p className={styles.loadingText}>Checking your session…</p>
          </div>
        ) : (
          <>
            <div className={styles.log} role="log" aria-live="polite" aria-busy={pending}>
              {messages.map((m) =>
                m.role === 'user' ? (
                  <div key={m.id} className={styles.userRow}>
                    <p className={styles.userBubble}>
                      <span className="visually-hidden">You: </span>
                      {m.text}
                    </p>
                  </div>
                ) : (
                  <div key={m.id}>
                    <ZenoBubble text={m.text} />
                    {m === newest && !pending && m.turn && (m.turn.link || m.turn.suggestions.length > 0) && (
                      <div className={styles.replies} data-testid="zeno-guide-replies">
                        {m.turn.link && (
                          <button
                            type="button"
                            className={styles.linkChip}
                            onClick={() => void openLink(m.turn!.link!)}
                            aria-disabled={opening || undefined}
                            data-testid="zeno-guide-link"
                          >
                            {m.turn.link.label} <Icon name="arrow" size={15} />
                          </button>
                        )}
                        {m.turn.suggestions.map((s) =>
                          s === SEE_SERVICES ? (
                            servicesHref ? (
                              <Link key={s} className={styles.chip} href={servicesHref} onClick={close}>
                                {s}
                              </Link>
                            ) : (
                              <button key={s} type="button" className={styles.chip} onClick={close}>
                                {s}
                              </button>
                            )
                          ) : (
                            <button key={s} type="button" className={styles.chip} onClick={() => void send(s)}>
                              {s}
                            </button>
                          ),
                        )}
                      </div>
                    )}
                  </div>
                ),
              )}
              {pending && (
                <div className={styles.zenoRow} role="status">
                  <span className={styles.avatar} aria-hidden="true">
                    <Icon name="sparkle" size={14} />
                  </span>
                  <p className={`${styles.zenoBubble} ${styles.typing}`}>
                    <span className="visually-hidden">Zeno is answering…</span>
                    <i aria-hidden="true" />
                    <i aria-hidden="true" />
                    <i aria-hidden="true" />
                  </p>
                </div>
              )}
              {linkProblem && !pending && (
                <div className={styles.failed} role="alert" data-testid="zeno-guide-link-problem">
                  <Icon name="alert" size={16} />
                  <p>{linkProblem}</p>
                </div>
              )}
              {failed && !pending && (
                <div className={styles.failed} role="alert">
                  <Icon name="alert" size={16} />
                  <p>{failed.message}</p>
                  <button type="button" className={styles.chip} onClick={() => void send(failed.text, failed.history)}>
                    Try again
                  </button>
                </div>
              )}
              <div ref={endRef} />
            </div>

            <form className={styles.composer} onSubmit={onSubmit}>
              <input
                className={styles.input}
                aria-label="Ask Zeno"
                placeholder={assistantMode ? 'Ask Zeno a question…' : 'Say next to continue…'}
                maxLength={1000}
                autoComplete="off"
                enterKeyHint="send"
                value={draft}
                onChange={(e) => setDraft(e.target.value)}
                onFocus={() => endRef.current?.scrollIntoView?.({ block: 'end' })}
              />
              <button type="submit" className={styles.send} disabled={pending || !draft.trim()} aria-label="Send">
                <Icon name="send" size={18} />
              </button>
            </form>

            {assistantMode ? (
              <p className={styles.foot}>
                Zeno&rsquo;s steps are BROKA&rsquo;s own guidance. The escrow services are independent businesses, not
                run by BROKA. Zeno can make mistakes.
              </p>
            ) : (
              <div className={styles.guestFoot}>
                <p className={styles.foot}>
                  Basic guest guide: fixed steps only, not the AI assistant. The escrow services are independent
                  businesses, not run by BROKA.
                </p>
                <button
                  type="button"
                  className={styles.guestSwitch}
                  onClick={() => setGuestChosen(false)}
                  data-testid="zeno-guest-sign-in"
                >
                  Sign in to ask Zeno questions
                </button>
              </div>
            )}
          </>
        )}
      </section>
    </div>
  )

  return (
    <>
      {open && <SessionWatcher onChange={onSession} />}
      <button
        ref={triggerRef}
        type="button"
        className={
          variant === 'inline' ? `${styles.inline} ${className ?? ''}` : `button ${styles.trigger} ${className ?? ''}`
        }
        aria-haspopup="dialog"
        aria-expanded={open}
        onClick={openGuide}
      >
        {variant === 'inline' ? (
          <>
            <Icon name="sparkle" size={15} /> {label}
          </>
        ) : (
          <>
            <span className={styles.triggerOrb} aria-hidden="true">
              <Icon name="sparkle" size={17} />
            </span>
            <span className={styles.triggerLabel}>{label}</span>
            <Icon name="arrow" size={17} />
          </>
        )}
      </button>
      {open && createPortal(panel, document.body)}
      {ownPrep.modal}
    </>
  )
}
