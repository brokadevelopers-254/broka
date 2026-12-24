'use client'

// Zeno on the website:
//
// - Signed-in storefront visitors get BROKA's full conversational AI assistant
//   (POST /api/stores/zeno/assistant -> POST /zeno/assistant/turn). Verified
//   escrow walkthrough steps stay deterministic on the server while free-form
//   questions, clarifications, and follow-ups go to the AI model with the
//   active escrow step and provider context.
//
// - Anonymous visitors without an account are never silently given fixed
//   responses as if they were talking to the AI model. They are offered the
//   existing webstore sign-in flow for the full AI assistant, with the public
//   fixed walkthrough (POST /api/stores/zeno/escrow) available only as an
//   explicitly labeled basic guest guide.
//
// The conversation belongs to the button that opened it, for as long as the
// page is open: closing the panel and opening it again keeps the visitor's
// place. "Start over" begins again from the button's own opener.
//
// ZENO'S LINK IS NOT A LINK (2026-12-09). On the step that opens a service, the
// chip under Zeno's reply opens "Prepare your deal" (TransactionPrep.tsx), not
// the service's own site: the visitor first says which side they are on and
// gets the other person's details, and the site opens from that step's
// "Continue to provider". The chip carries the provider, the side and the
// domain the server named; none is trusted alone.
import Link from 'next/link'
import { type FormEvent, useEffect, useId, useRef, useState } from 'react'
import { createPortal } from 'react-dom'

import { type SessionState, useSession } from '@/lib/session-client'
import { webFetch } from '@/lib/web-api'
import {
  ASSISTANT_PATH,
  assistantTurn,
  buildVisualGuideContext,
  canonicalVisualProviderId,
  GUIDE_OPENERS,
  GUIDE_PATH,
  type GuideEntry,
  type GuideLink,
  type GuideTurn,
  guideTurn,
  latestStep,
  nextShownAssetIds,
  replyBlocks,
  SEE_SERVICES,
  supportsKenyaEscrowVisualGuide,
  type VisualDealInput,
  type VisualGuide,
} from '@/lib/zeno-guide'

import { asset } from '@/lib/links'
import { Icon } from './Icon'
import { SignInPanel } from './SignInPanel'
import { useProviderPrep } from './TransactionPrep'
import { ZenoVisualCard } from './ZenoVisualCard'
import styles from './ZenoGuide.module.css'

type ChatMode = 'assistant' | 'guest'

const IDLE_SESSION: SessionState = { status: 'loading' }

/** Subscribes to the storefront session only while Zeno's panel is open,
 *  so unopened Zeno buttons never trigger an extra /api/stores/session fetch. */
function SessionWatcher({ onChange }: { onChange: (s: SessionState) => void }) {
  const current = useSession()
  useEffect(() => {
    onChange(current)
  }, [current, onChange])
  return null
}

interface Message {
  id: number
  role: 'user' | 'zeno'
  text: string
  /** Zeno's: what to offer under it while it is the newest. */
  turn?: GuideTurn
}

interface PendingAuth {
  text: string
  history: GuideEntry[]
  message: string
}

/** The transcript as the API reads it. */
const historyOf = (messages: Message[]): GuideEntry[] =>
  messages.map((m) => ({ role: m.role === 'user' ? 'user' : 'assistant', content: m.text }))

function ZenoBubble({ text }: { text: string }) {
  return (
    <div className={styles.zenoRow}>
      <span className={styles.avatar} aria-hidden="true">
        {/* eslint-disable-next-line @next/next/no-img-element */}
        <img src={asset('/zeno-icon.png')} alt="" className={styles.zenoImg} />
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
  visualProviderId,
  visualDeal,
}: {
  /** What the visitor says to Zeno when the panel first opens. */
  prompt?: string
  label?: string
  /** 'primary': the full-width call to action; 'inline': a small pill beside a service; 'escrow': emerald shield pill for chat headers. */
  variant?: 'primary' | 'inline' | 'escrow'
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
  /** Provider this button opens Zeno for: Kenya Escrow starts directly in the
   *  visual guide (manifest id or directory id, or domain via the directory).
   *  Other providers ignore it and keep their existing guidance. */
  visualProviderId?: string
  /** Public, non-sensitive deal hints (buyer/seller side, item summary) to give
   *  the visual guide. Never pass counterparty details from TransactionPrep. */
  visualDeal?: VisualDealInput
}) {
  // Used only when the host passes no onOpenProvider (it holds its own dialog then).
  const ownPrep = useProviderPrep()
  const initialVisualProviderId =
    visualProviderId && supportsKenyaEscrowVisualGuide(visualProviderId)
      ? canonicalVisualProviderId(visualProviderId)
      : null
  const [session, setSession] = useState<SessionState>(IDLE_SESSION)
  const [mode, setMode] = useState<ChatMode>('assistant')
  const [authRequired, setAuthRequired] = useState<PendingAuth | null>(null)
  const [linkProblem, setLinkProblem] = useState<string | null>(null)
  const [opening, setOpening] = useState(false)
  const [open, setOpen] = useState(false)
  const [messages, setMessages] = useState<Message[]>([])
  const [pending, setPending] = useState(false)
  const [failed, setFailed] = useState<{ text: string; history: GuideEntry[]; message: string } | null>(null)
  const [draft, setDraft] = useState('')
  const nextId = useRef(1)
  // Visual guide continuity across turns: last stage/type confirmed by the
  // server and reference pictures already shown (so follow-ups don't repeat
  // the same screenshot or drop product/service context).
  const visualStateRef = useRef<{ last: VisualGuide | null; shownIds: string[] }>({ last: null, shownIds: [] })
  const startedRef = useRef(false)
  const triggerRef = useRef<HTMLButtonElement>(null)
  const closeRef = useRef<HTMLButtonElement>(null)
  const endRef = useRef<HTMLDivElement>(null)
  const titleId = useId()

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

  /** Sends [text] to Zeno after [history] on the active mode's route. Never
   *  silently falls back from the AI assistant to the fixed guest guide. */
  const send = async (
    text: string,
    history: GuideEntry[] = historyOf(messages),
    targetMode: ChatMode = mode,
  ) => {
    const said = text.trim().slice(0, 1000)
    if (!said || pending) return
    setFailed(null)
    setAuthRequired(null)
    setLinkProblem(null)
    const mine: Message = { id: nextId.current++, role: 'user', text: said }
    setMessages((m) => [...m, mine])
    setPending(true)
    const path = targetMode === 'assistant' ? ASSISTANT_PATH : GUIDE_PATH
    // Only the AI assistant route carries guide_context; the fixed guest guide
    // has no visual-guide engine and stays on its own fixed walkthrough.
    const guideContext =
      targetMode === 'assistant'
        ? buildVisualGuideContext({
            providerId: initialVisualProviderId,
            last: visualStateRef.current.last,
            shownIds: visualStateRef.current.shownIds,
            deal: visualDeal,
          })
        : null
    const r = await webFetch<GuideTurn>(path, {
      method: 'POST',
      body: { message: said, history, ...(guideContext ? { guide_context: guideContext } : {}) },
    })
    setPending(false)
    if (r.ok) {
      const turn = targetMode === 'assistant' ? assistantTurn(r.data) : guideTurn(r.data)
      if (turn.reply) {
        if (turn.visualGuide) {
          visualStateRef.current = {
            last: turn.visualGuide,
            shownIds: nextShownAssetIds(visualStateRef.current.shownIds, turn.visualGuide),
          }
        }
        setMessages((m) => [...m, { id: nextId.current++, role: 'zeno', text: turn.reply, turn }])
        return
      }
    }
    // Not sent, as far as the conversation goes: what was said comes off it,
    // so the next try sends the same transcript the server would have read.
    setMessages((m) => m.filter((x) => x.id !== mine.id))
    if (!r.ok && r.status === 401 && targetMode === 'assistant') {
      setAuthRequired({
        text: said,
        history,
        message: r.error.message || 'Sign in to continue chatting with Zeno.',
      })
      return
    }
    setFailed({
      text: said,
      history,
      message: r.ok ? "Zeno didn't answer that. Try again." : r.error.message,
    })
  }

  const resetVisual = () => {
    visualStateRef.current = { last: null, shownIds: [] }
  }

  const start = (targetMode: ChatMode = mode) => {
    startedRef.current = true
    resetVisual()
    setMode(targetMode)
    setMessages([])
    setFailed(null)
    setAuthRequired(null)
    setLinkProblem(null)
    void send(prompt, [], targetMode)
  }

  const startGuestGuide = () => {
    resetVisual()
    setMode('guest')
    setAuthRequired(null)
    setFailed(null)
    setMessages([])
    startedRef.current = true
    void send(prompt, [], 'guest')
  }

  const switchToAssistant = () => {
    resetVisual()
    setMode('assistant')
    setAuthRequired(null)
    setFailed(null)
    setMessages([])
    if (session.status === 'signed_in') {
      startedRef.current = true
      void send(prompt, [], 'assistant')
    } else {
      startedRef.current = false
    }
  }

  const handleSignedIn = () => {
    setMode('assistant')
    const resume = authRequired
    setAuthRequired(null)
    if (resume) {
      startedRef.current = true
      void send(resume.text, resume.history, 'assistant')
      return
    }
    if (messages.length === 0) {
      startedRef.current = true
      void send(prompt, [], 'assistant')
    }
  }

  const openGuide = () => {
    setOpen(true)
    if (messages.length === 0 && !pending && !authRequired) {
      if (mode === 'guest') {
        start('guest')
      } else if (session.status === 'signed_in') {
        start('assistant')
      }
    }
  }

  // If the visitor opened Zeno while the session check was still in flight and
  // they turn out to be signed in, start the AI conversation automatically.
  useEffect(() => {
    if (!open || mode !== 'assistant' || startedRef.current) return
    if (session.status === 'signed_in' && messages.length === 0 && !pending && !authRequired && !failed) {
      startedRef.current = true
      let cancelled = false
      queueMicrotask(() => {
        if (!cancelled) void send(prompt, [], 'assistant')
      })
      return () => {
        cancelled = true
      }
    }
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [open, mode, session.status, messages.length, pending, authRequired, failed, prompt])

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

  // The newest message in view, as a chat keeps it.
  useEffect(() => {
    if (!open) return
    const reduce = typeof window.matchMedia === 'function' && window.matchMedia('(prefers-reduced-motion: reduce)').matches
    endRef.current?.scrollIntoView?.({ block: 'end', behavior: reduce ? 'auto' : 'smooth' })
  }, [open, messages, pending, failed, authRequired])

  const onSubmit = (e: FormEvent) => {
    e.preventDefault()
    if (!draft.trim() || pending) return
    void send(draft)
    setDraft('')
  }

  const newest = [...messages].reverse().find((m) => m.role === 'zeno')
  const step = latestStep(messages.filter((m) => m.role === 'zeno').map((m) => m.text))
  const showGuestBanner = mode === 'guest'
  const showInitialSignIn =
    mode === 'assistant' && !pending && !authRequired && messages.length === 0 && session.status === 'signed_out'
  const showLoadingSession =
    mode === 'assistant' && !pending && !authRequired && messages.length === 0 && session.status === 'loading'
  const showComposer = !showInitialSignIn && !showLoadingSession && !(authRequired && messages.length === 0)

  const panel = (
    <div className={styles.scrim} onClick={close}>
      <section
        className={styles.panel}
        role="dialog"
        aria-modal="true"
        aria-labelledby={titleId}
        data-testid="zeno-guide"
        data-mode={mode}
        onClick={(e) => e.stopPropagation()}
      >
        <header className={styles.head}>
          <span className={styles.orb} aria-hidden="true">
            {/* eslint-disable-next-line @next/next/no-img-element */}
            <img src={asset('/zeno-icon.png')} alt="" className={styles.zenoImg} />
          </span>
          <div className={styles.headText}>
            <h2 id={titleId}>Zeno</h2>
            <p>{mode === 'assistant' ? 'AI escrow assistant' : 'Basic guest guide · no AI'}</p>
          </div>
          <button
            type="button"
            className={styles.headButton}
            onClick={() => start(mode)}
            disabled={pending || showInitialSignIn || showLoadingSession}
            aria-label="Start over"
          >
            <Icon name="restart" size={18} />
          </button>
          <button ref={closeRef} type="button" className={styles.headButton} onClick={close} aria-label="Close Zeno's guide">
            <Icon name="close" size={18} />
          </button>
        </header>

        {showGuestBanner && (
          <div className={styles.modeBanner} data-testid="zeno-guest-banner">
            <span>Basic guest guide with fixed escrow steps (no AI).</span>
            <button type="button" className={styles.modeSwitch} onClick={switchToAssistant}>
              Sign in for AI Zeno
            </button>
          </div>
        )}

        {step && (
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

        <div className={styles.log} role="log" aria-live="polite" aria-busy={pending || showLoadingSession}>
          {showLoadingSession && (
            <div className={styles.zenoRow} role="status">
              <span className={styles.avatar} aria-hidden="true">
                <Icon name="sparkle" size={14} />
              </span>
              <p className={`${styles.zenoBubble} ${styles.typing}`}>
                <span className="visually-hidden">Checking your sign-in…</span>
                <i aria-hidden="true" />
                <i aria-hidden="true" />
                <i aria-hidden="true" />
              </p>
            </div>
          )}

          {showInitialSignIn && (
            <div className={styles.authGate} data-testid="zeno-auth-gate">
              <SignInPanel
                title="Sign in to chat with Zeno"
                lead="Zeno's AI assistant needs your BROKA account to answer follow-up questions and keep your conversation in context."
                onSignedIn={handleSignedIn}
              />
              <div className={styles.guestOption}>
                <p>Just want the fixed escrow checklist without signing in?</p>
                <button
                  type="button"
                  className={styles.chip}
                  onClick={startGuestGuide}
                  data-testid="zeno-guest-guide-button"
                >
                  Use basic guest guide (no AI)
                </button>
              </div>
            </div>
          )}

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
                {m.turn?.visualGuide && (
                  <ZenoVisualCard
                    guide={m.turn.visualGuide}
                    disabled={pending}
                    showControls={m === newest && !pending}
                    onSend={(msg) => void send(msg)}
                  />
                )}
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
          {authRequired && !pending && (
            <div className={styles.authGate} role="alert" data-testid="zeno-auth-required">
              <div className={styles.failed}>
                <Icon name="alert" size={16} />
                <p>{authRequired.message}</p>
              </div>
              <SignInPanel
                title="Sign in to continue with Zeno"
                lead="Your session ended. Sign in to keep chatting with Zeno's AI assistant."
                onSignedIn={handleSignedIn}
              />
              <div className={styles.guestOption}>
                <button
                  type="button"
                  className={styles.chip}
                  onClick={startGuestGuide}
                  data-testid="zeno-guest-guide-button"
                >
                  Use basic guest guide (no AI)
                </button>
              </div>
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

        {showComposer && (
          <form className={styles.composer} onSubmit={onSubmit}>
            <input
              className={styles.input}
              aria-label="Ask Zeno"
              placeholder={mode === 'assistant' ? 'Ask Zeno anything about escrow…' : 'Type a step or say “next”'}
              maxLength={1000}
              autoComplete="off"
              enterKeyHint="send"
              value={draft}
              onChange={(e) => setDraft(e.target.value)}
            />
            <button type="submit" className={styles.send} disabled={pending || !draft.trim()} aria-label="Send">
              <Icon name="send" size={18} />
            </button>
          </form>
        )}
        <p className={styles.foot}>
          Zeno&rsquo;s guidance is provided by BROKA. The escrow services are independent businesses, not run by BROKA.
        </p>
      </section>
    </div>
  )

  return (
    <>
      <button
        ref={triggerRef}
        type="button"
        className={
          variant === 'escrow'
            ? `${styles.escrow} ${className ?? ''}`
            : variant === 'inline'
              ? `${styles.inline} ${className ?? ''}`
              : `button ${styles.trigger} ${className ?? ''}`
        }
        aria-haspopup="dialog"
        aria-expanded={open}
        onClick={openGuide}
      >
        {variant === 'escrow' ? (
          <>
            <Icon name="shield" size={14} />
            <span>{label}</span>
          </>
        ) : variant === 'inline' ? (
          <>
            {/* eslint-disable-next-line @next/next/no-img-element */}
            <img src={asset('/zeno-icon.png')} alt="" className={styles.inlineZenoIcon} /> {label}
          </>
        ) : (
          <>
            <span className={styles.triggerOrb} aria-hidden="true">
              {/* eslint-disable-next-line @next/next/no-img-element */}
              <img src={asset('/zeno-icon.png')} alt="" className={styles.zenoImg} />
            </span>
            <span className={styles.triggerLabel}>{label}</span>
            <Icon name="arrow" size={17} />
          </>
        )}
      </button>
      {open && <SessionWatcher onChange={setSession} />}
      {open && createPortal(panel, document.body)}
      {ownPrep.modal}
    </>
  )
}
