'use client'

// Zeno on the website:
//
// - Every escrow entry point resolves through one provider activation rule
//   (lib/zeno-guide.ts escrowGuideActivation): the chosen provider decides the
//   visual-guide provider_id and opener. Kenya Escrow launches its verified
//   visual guide; other providers get their own guidance and never Kenya
//   Escrow's screenshots. With no provider chosen, Zeno asks which service
//   first (local provider picker + ordinary composer) instead of silently
//   assuming one or auto-running the old text-only walkthrough.
//
// - Signed-in storefront visitors use the full conversational AI assistant
//   (POST /api/stores/zeno/assistant -> POST /zeno/assistant/turn). Anonymous
//   visitors get a guest provider-selection journey: Kenya Escrow's visual
//   guide runs on the public route's model-free reference path (real visual
//   cards, zero model spend), other providers run their fixed walkthrough,
//   and "Sign in for AI Zeno" switches into the full AI assistant (signing in
//   when needed).
//
// The conversation belongs to the button that opened it, for as long as the
// page is open: closing the panel and opening it again keeps the visitor's
// place. "Start over" begins again from the active provider's opener (or the
// provider picker when none was chosen).
//
// ZENO'S LINK IS NOT A LINK (2026-12-09). On the step that opens a service, the
// chip under Zeno's reply opens "Prepare your deal" (TransactionPrep.tsx), not
// the service's own site: the visitor first says which side they are on and
// gets the other person's details, and the site opens from that step's
// "Continue to provider". The chip carries the provider, the side and the
// domain the server named; none is trusted alone.
import Link from 'next/link'
import { type FormEvent, useCallback, useEffect, useId, useRef, useState } from 'react'
import { createPortal } from 'react-dom'

import { type EscrowProvider, readDirectory } from '@/lib/escrow-providers'
import { type SessionState, useSession } from '@/lib/session-client'
import { webFetch } from '@/lib/web-api'
import {
  ASSISTANT_PATH,
  assistantTurn,
  buildVisualGuideContext,
  type EscrowGuideActivation,
  escrowGuideActivation,
  GUIDE_OPENERS,
  GUIDE_PATH,
  type GuideEntry,
  type GuideLink,
  type GuideTurn,
  guideTurn,
  latestStep,
  matchProviderChoice,
  nextShownAssetIds,
  orderChoiceLabel,
  PROVIDER_SELECTION_TEXT,
  replyBlocks,
  SEE_SERVICES,
  type VisualDealInput,
  type VisualGuide,
} from '@/lib/zeno-guide'

import { asset } from '@/lib/links'
import { orderPath, sellerOrderPath } from '@/lib/orders'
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
  prompt,
  label = 'Let Zeno guide me, step by step',
  variant = 'primary',
  servicesHref,
  className,
  onOpenProvider,
  visualProviderId,
  visualDeal,
  providers,
}: {
  /** Fallback opener for non-visual provider entries; provider activation
   *  supplies the canonical opener for Kenya Escrow and picker choices. */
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
  /** Provider this button opens Zeno for (directory or manifest id). Omit
   *  only when Zeno should establish the provider with the visitor first. */
  visualProviderId?: string
  /** Public, non-sensitive deal hints (buyer/seller side, item summary, amount)
   *  to give the guide. Never pass counterparty details from TransactionPrep. */
  visualDeal?: VisualDealInput
  /** Listed providers from the page's directory, used as choices when no
   *  provider was preselected. Never a typed-in fallback copy. */
  providers?: EscrowProvider[]
}) {
  // Used only when the host passes no onOpenProvider (it holds its own dialog then).
  const ownPrep = useProviderPrep()
  const [activeProvider, setActiveProvider] = useState<EscrowGuideActivation>(() =>
    escrowGuideActivation({
      providerId: visualProviderId,
      providerName: (providers ?? []).find((p) => p.id === visualProviderId)?.name,
      prompt,
      role: visualDeal?.role,
    }),
  )
  const [session, setSession] = useState<SessionState>(IDLE_SESSION)
  const [mode, setMode] = useState<ChatMode>('assistant')
  const [explicitSignIn, setExplicitSignIn] = useState(false)
  const [authRequired, setAuthRequired] = useState<PendingAuth | null>(null)
  const [linkProblem, setLinkProblem] = useState<string | null>(null)
  const [opening, setOpening] = useState(false)
  const [open, setOpen] = useState(false)
  const [messages, setMessages] = useState<Message[]>([])
  const [pending, setPending] = useState(false)
  const [failed, setFailed] = useState<{ text: string; history: GuideEntry[]; message: string } | null>(null)
  const [draft, setDraft] = useState('')
  // Populated from the directory endpoint only when the host passed no list.
  const [fetchedProviders, setFetchedProviders] = useState<EscrowProvider[]>([])
  const listedProviders = providers && providers.length > 0 ? providers : fetchedProviders
  const [directoryLoading, setDirectoryLoading] = useState(false)
  const [directoryFailed, setDirectoryFailed] = useState(false)
  const nextId = useRef(1)
  // Visual guide continuity across turns: last stage/type confirmed by the
  // server and reference pictures already shown (so follow-ups don't repeat
  // the same screenshot or drop product/service context). Reset whenever the
  // provider changes so Kenya Escrow's picture never leaks into another service.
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
   *  silently falls back from the AI assistant to the fixed guest guide.
   *  guide_context is only attached for a verified visual-guide provider (or
   *  once the server returned a visual_guide state), never for another service. */
  const send = async (
    text: string,
    history: GuideEntry[] = historyOf(messages),
    targetMode: ChatMode = mode,
    providerOverride?: EscrowGuideActivation,
    opts: { allowVisual?: boolean } = {},
  ) => {
    const said = text.trim().slice(0, 1000)
    if (!said || pending) return
    const provider = providerOverride ?? activeProvider
    const allowVisual = opts.allowVisual !== false
    setFailed(null)
    setAuthRequired(null)
    setLinkProblem(null)
    const mine: Message = { id: nextId.current++, role: 'user', text: said }
    setMessages((m) => [...m, mine])
    setPending(true)
    const path = targetMode === 'assistant' ? ASSISTANT_PATH : GUIDE_PATH
    const guideContext = allowVisual
      ? buildVisualGuideContext({
          providerId: provider.providerId,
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
      const rawTurn = targetMode === 'assistant' ? assistantTurn(r.data) : guideTurn(r.data)
      // Another provider's room never renders or stores Kenya Escrow's visual card,
      // even if a stale server reply carried one.
      const turn =
        !provider.usesVisualGuide && provider.providerId !== null && rawTurn.visualGuide
          ? { ...rawTurn, visualGuide: undefined }
          : rawTurn
      if (turn.reply) {
        if (turn.visualGuide) {
          visualStateRef.current = {
            last: turn.visualGuide,
            shownIds: nextShownAssetIds(visualStateRef.current.shownIds, turn.visualGuide),
          }
          // A visitor typing "Kenya Escrow" from the general picker entered its
          // visual guide organically: adopt it so follow-ups keep guide_context
          // and the picker chips step aside.
          if (provider.needsProviderSelection) {
            setActiveProvider(
              escrowGuideActivation({ providerId: turn.visualGuide.providerId, role: visualDeal?.role }),
            )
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

  const showProviderPicker = (targetMode: ChatMode) => {
    resetVisual()
    setMode(targetMode)
    setMessages([{ id: nextId.current++, role: 'zeno', text: PROVIDER_SELECTION_TEXT }])
    setFailed(null)
    setAuthRequired(null)
    setLinkProblem(null)
    setExplicitSignIn(false)
    startedRef.current = true
  }

  const start = (targetMode: ChatMode = mode, providerOverride?: EscrowGuideActivation) => {
    const p = providerOverride ?? activeProvider
    startedRef.current = true
    resetVisual()
    setMode(targetMode)
    setMessages([])
    setFailed(null)
    setAuthRequired(null)
    setLinkProblem(null)
    if (p.needsProviderSelection) {
      showProviderPicker(targetMode)
      return
    }
    void send(p.opener, [], targetMode, p)
  }

  /** Guest's entry journey: provider selection when no provider was chosen;
   *  otherwise the chosen provider's guest guide (visual reference card for
   *  Kenya Escrow, its own walkthrough for another provider). Never a blocking
   *  text-only dead end on a visual-guide entry. */
  const startGuestExperience = useCallback(() => {
    if (activeProvider.needsProviderSelection) {
      showProviderPicker('guest')
    } else {
      start('guest', activeProvider)
    }
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [activeProvider, visualDeal])

  /** Explicitly chosen plain checklist (e.g. after an expired-session 401):
   *  labelled basic guest guide, no guide_context and no visual cards. */
  const startGuestBasicChecklist = () => {
    resetVisual()
    setMode('guest')
    setExplicitSignIn(false)
    setAuthRequired(null)
    setFailed(null)
    setMessages([])
    startedRef.current = true
    const text = activeProvider.needsProviderSelection ? GUIDE_OPENERS.buying : activeProvider.opener
    void send(text, [], 'guest', activeProvider, { allowVisual: false })
  }

  const switchToAssistant = () => {
    resetVisual()
    setMode('assistant')
    setAuthRequired(null)
    setFailed(null)
    setMessages([])
    setExplicitSignIn(session.status !== 'signed_in')
    if (session.status === 'signed_in') {
      startedRef.current = true
      if (activeProvider.needsProviderSelection) {
        showProviderPicker('assistant')
      } else {
        void send(activeProvider.opener, [], 'assistant', activeProvider)
      }
    } else {
      startedRef.current = false
    }
  }

  const handleSignedIn = () => {
    setMode('assistant')
    setExplicitSignIn(false)
    const resume = authRequired
    setAuthRequired(null)
    if (resume) {
      startedRef.current = true
      void send(resume.text, resume.history, 'assistant')
      return
    }
    startedRef.current = true
    if (activeProvider.needsProviderSelection) {
      showProviderPicker('assistant')
    } else {
      void send(activeProvider.opener, [], 'assistant', activeProvider)
    }
  }

  /** Shared provider-picker activation: every provider choice (chip or typed
   *  name) comes through here, so general and specific entry points behave
   *  identically. Switching provider starts a clean room with reset visual state. */
  const selectProvider = (option: { id: string; name: string }) => {
    const next = escrowGuideActivation({
      providerId: option.id,
      providerName: option.name,
      role: visualDeal?.role,
    })
    const targetMode: ChatMode = session.status === 'signed_out' ? 'guest' : 'assistant'
    setActiveProvider(next)
    setExplicitSignIn(false)
    start(targetMode, next)
  }

  const openGuide = () => {
    setOpen(true)
    if (messages.length === 0 && !pending && !authRequired && !explicitSignIn) {
      if (session.status === 'signed_out' || mode === 'guest') {
        startGuestExperience()
      } else if (session.status === 'signed_in') {
        start('assistant')
      }
    }
  }

  // Once the session check resolves (or opens with it already known), start the
  // provider-specific guide, or the provider picker when none was chosen.
  useEffect(() => {
    if (!open || startedRef.current || explicitSignIn || pending || authRequired || failed) return
    if (messages.length !== 0 || session.status === 'loading') return
    queueMicrotask(() => {
      // startedRef guards against a duplicate send across renders; unlike a
      // cancelled flag, this microtask cannot be dropped by a state-only render.
      if (startedRef.current) return
      if (session.status === 'signed_in') start('assistant')
      else startGuestExperience()
    })
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [open, mode, session.status, messages.length, pending, authRequired, failed, explicitSignIn, activeProvider])

  // Load the listed providers for the picker only if the host had no directory
  // to pass. A failed fetch never falls back to a typed-in provider list.
  useEffect(() => {
    if (!open || !activeProvider.needsProviderSelection || listedProviders.length > 0 || directoryLoading || directoryFailed) {
      return
    }
    let cancelled = false
    // Deferred a microtask so the effect body itself never sets state synchronously.
    queueMicrotask(() => {
      if (cancelled) return
      setDirectoryLoading(true)
      void webFetch<unknown>('/api/stores/escrow-providers').then((r) => {
        if (cancelled) return
        setDirectoryLoading(false)
        const dir = r.ok ? readDirectory(r.data) : null
        if (dir) setFetchedProviders(dir.providers)
        else setDirectoryFailed(true)
      })
    })
    return () => {
      cancelled = true
    }
  }, [open, activeProvider.needsProviderSelection, listedProviders.length, directoryLoading, directoryFailed])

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
    const text = draft.trim()
    if (!text || pending) return
    // While Zeno is establishing which service the visitor wants, a typed
    // provider name activates that provider through the same path as its chip.
    if (activeProvider.needsProviderSelection) {
      const matched = matchProviderChoice(text, listedProviders)
      if (matched) {
        setDraft('')
        selectProvider(matched)
        return
      }
    }
    void send(text)
    setDraft('')
  }

  const newest = [...messages].reverse().find((m) => m.role === 'zeno')
  const step = latestStep(messages.filter((m) => m.role === 'zeno').map((m) => m.text))
  const showGuestBanner = mode === 'guest'
  const guestHasVisual = activeProvider.usesVisualGuide || messages.some((m) => m.turn?.visualGuide)
  const showInitialSignIn =
    explicitSignIn && mode === 'assistant' && !pending && !authRequired && messages.length === 0 && session.status === 'signed_out'
  const showLoadingSession =
    !explicitSignIn && mode === 'assistant' && !pending && !authRequired && messages.length === 0 && session.status === 'loading'
  const showComposer = !showInitialSignIn && !showLoadingSession && !(authRequired && messages.length === 0)
  const showPickerBar =
    activeProvider.needsProviderSelection && !showInitialSignIn && !showLoadingSession && !explicitSignIn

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
            <p>
              {mode === 'assistant'
                ? activeProvider.usesVisualGuide
                  ? `${activeProvider.providerName} visual guide`
                  : 'AI escrow assistant'
                : guestHasVisual
                  ? 'Guest visual reference guide · no AI'
                  : 'Basic guest guide · no AI'}
            </p>
          </div>
          <button
            type="button"
            className={styles.headButton}
            onClick={() => (mode === 'guest' ? startGuestExperience() : start(mode))}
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
            <span>
              {guestHasVisual
                ? 'Guest visual guide with verified reference screenshots (no AI).'
                : 'Basic guest guide with fixed escrow steps (no AI).'}
            </span>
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
                title="Sign in to chat with Zeno's AI assistant"
                lead="Sign in for full AI follow-up answers on your chosen provider, or close this and use the guest visual or walkthrough guide."
                onSignedIn={handleSignedIn}
              />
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
                {m.turn?.visualGuide && (activeProvider.usesVisualGuide || activeProvider.providerId === null) && (
                  <ZenoVisualCard
                    guide={m.turn.visualGuide}
                    disabled={pending}
                    showControls={m === newest && !pending}
                    onSend={(msg) => void send(msg)}
                  />
                )}
                {m === newest && !pending && m.turn && (m.turn.link || m.turn.suggestions.length > 0 || (m.turn.orderChoices?.length ?? 0) > 0) && (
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
                    {/* No deal in hand: the orders Zeno can walk through, each
                        opening its own page where the guide has the deal. */}
                    {(m.turn.orderChoices ?? []).map((c) => (
                      <Link
                        key={c.orderId}
                        className={styles.chip}
                        href={c.role === 'seller' ? sellerOrderPath(c.orderId) : orderPath(c.orderId)}
                        onClick={close}
                        data-testid={`zeno-order-choice-${c.orderId}`}
                      >
                        {orderChoiceLabel(c)} <Icon name="arrow" size={14} />
                      </Link>
                    ))}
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
                  onClick={startGuestBasicChecklist}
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

        {showPickerBar && (
          <div className={styles.replies} data-testid="zeno-provider-picker" aria-label="Choose an escrow service">
            {listedProviders.map((p) => (
              <button
                key={p.id}
                type="button"
                className={styles.chip}
                data-testid={`zeno-provider-choice-${p.id}`}
                onClick={() => selectProvider(p)}
              >
                {p.name}
              </button>
            ))}
            {listedProviders.length === 0 && (
              <>
                <p>
                  {directoryLoading
                    ? 'Loading escrow services…'
                    : 'The list of escrow services could not be loaded. You can type a service name, or try again.'}
                </p>
                {!directoryLoading && (
                  <button
                    type="button"
                    className={styles.chip}
                    onClick={() => {
                      setDirectoryFailed(false)
                    }}
                  >
                    Retry services list
                  </button>
                )}
              </>
            )}
          </div>
        )}

        {showComposer && (
          <form className={styles.composer} onSubmit={onSubmit}>
            <input
              className={styles.input}
              aria-label="Ask Zeno"
              placeholder={mode === 'assistant' ? 'Ask Zeno anything about escrow…' : 'Ask about the step or type a service…'}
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
