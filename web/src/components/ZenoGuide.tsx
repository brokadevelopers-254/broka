'use client'

// "Let Zeno guide me, step by step" on the website: Zeno walking a buyer - or
// a store - through paying with an escrow service, one step at a time, in a
// panel over the page. It is the app's walkthrough, word for word: every
// reply is the API's (lib/zeno-guide.ts), with the replies to tap under the
// newest one and, on the step that opens the service, a link to its own site.
//
// It is offered wherever the website talks about paying with escrow: the
// escrow box (the cart, a product page, the store's details), a store's home
// page, and the order pages where the buyer chooses how to pay and the store
// is paid. No account and no app needed.
//
// The conversation belongs to the button that opened it, for as long as the
// page is open: closing the panel and opening it again keeps the visitor's
// place - between two steps they will often be on the service's own site, in
// another tab. "Start over" begins again from the button's own opener.
//
// ZENO'S LINK IS NOT A LINK (2026-12-09). On the step that opens a service, the
// chip under Zeno's reply opens "Prepare your deal" (TransactionPrep.tsx), not
// the service's own site: the visitor first says which side they are on and
// gets the other person's details, and the site opens from that step's
// "Continue to provider". The chip carries the provider, the side and the
// domain the server named; none is trusted alone. The HOST passes
// onOpenProvider when it has the provider list (the escrow box, the order
// page); without one, this fetches the list when the chip is pressed. Either
// way the link opens nothing unless its id, its address and its domain agree
// with the list, and says why when it does not.
import Link from 'next/link'
import { type FormEvent, useEffect, useId, useRef, useState } from 'react'
import { createPortal } from 'react-dom'

import { webFetch } from '@/lib/web-api'
import {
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
import { useProviderPrep } from './TransactionPrep'
import styles from './ZenoGuide.module.css'

interface Message {
  id: number
  role: 'user' | 'zeno'
  text: string
  /** Zeno's: what to offer under it while it is the newest. */
  turn?: GuideTurn
}

/** The transcript as the API reads it. */
const historyOf = (messages: Message[]): GuideEntry[] =>
  messages.map((m) => ({ role: m.role === 'user' ? 'user' : 'assistant', content: m.text }))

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
  const [messages, setMessages] = useState<Message[]>([])
  const [pending, setPending] = useState(false)
  const [failed, setFailed] = useState<{ text: string; history: GuideEntry[]; message: string } | null>(null)
  const [draft, setDraft] = useState('')
  const nextId = useRef(1)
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

  /** Says [text] to Zeno after [history] (the conversation as it stands). */
  const send = async (text: string, history: GuideEntry[] = historyOf(messages)) => {
    const said = text.trim().slice(0, 1000)
    if (!said || pending) return
    setFailed(null)
    setLinkProblem(null)
    const mine: Message = { id: nextId.current++, role: 'user', text: said }
    setMessages((m) => [...m, mine])
    setPending(true)
    const r = await webFetch<GuideTurn>(GUIDE_PATH, { method: 'POST', body: { message: said, history } })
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
    setFailed({ text: said, history, message: r.ok ? "Zeno didn't answer that. Try again." : r.error.message })
  }

  const start = () => {
    setMessages([])
    void send(prompt, [])
  }

  const openGuide = () => {
    setOpen(true)
    // A first open starts the walkthrough; opening it again keeps their place.
    if (messages.length === 0 && !pending) start()
  }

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
  }, [open, messages, pending, failed])

  const onSubmit = (e: FormEvent) => {
    e.preventDefault()
    if (!draft.trim() || pending) return
    void send(draft)
    setDraft('')
  }

  const newest = [...messages].reverse().find((m) => m.role === 'zeno')
  const step = newest ? stepOf(newest.text) : null

  const panel = (
    <div className={styles.scrim} onClick={close}>
      <section
        className={styles.panel}
        role="dialog"
        aria-modal="true"
        aria-labelledby={titleId}
        data-testid="zeno-guide"
        onClick={(e) => e.stopPropagation()}
      >
        <header className={styles.head}>
          <span className={styles.orb} aria-hidden="true">
            <Icon name="sparkle" size={20} />
          </span>
          <div className={styles.headText}>
            <h2 id={titleId}>Zeno</h2>
            <p>Your escrow guide · step by step</p>
          </div>
          <button type="button" className={styles.headButton} onClick={start} disabled={pending} aria-label="Start over">
            <Icon name="restart" size={18} />
          </button>
          <button ref={closeRef} type="button" className={styles.headButton} onClick={close} aria-label="Close Zeno's guide">
            <Icon name="close" size={18} />
          </button>
        </header>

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
            placeholder="Ask Zeno, or say “next”"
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
        <p className={styles.foot}>
          Zeno&rsquo;s steps are BROKA&rsquo;s own guidance. The escrow services are independent businesses, not run by
          BROKA.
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
