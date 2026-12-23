'use client'

import { useEffect, useId, useRef, useState, type FormEvent, type KeyboardEvent as ReactKeyboardEvent } from 'react'

import { newKey, webFetch } from '@/lib/web-api'

import { Icon } from './Icon'
import styles from './store-owner-report.module.css'

const CATEGORIES = [
  { value: 'seller_conduct', label: 'Seller conduct' },
  { value: 'safety', label: 'Safety concern' },
  { value: 'other', label: 'Other' },
] as const

export function StoreOwnerReport({ storeId, storeName }: { storeId: string; storeName: string }) {
  const [open, setOpen] = useState(false)
  const [category, setCategory] = useState<(typeof CATEGORIES)[number]['value']>('seller_conduct')
  const [description, setDescription] = useState('')
  const [pending, setPending] = useState(false)
  const [error, setError] = useState<string | null>(null)
  const [success, setSuccess] = useState<string | null>(null)
  const dialogRef = useRef<HTMLDivElement>(null)
  const closeRef = useRef<HTMLButtonElement>(null)
  const titleId = useId()

  useEffect(() => {
    if (!open) return
    const previous = document.activeElement as HTMLElement | null
    closeRef.current?.focus()
    const overflow = document.body.style.overflow
    document.body.style.overflow = 'hidden'
    return () => {
      document.body.style.overflow = overflow
      previous?.focus?.()
    }
  }, [open])

  function close() {
    setOpen(false)
    setError(null)
    setSuccess(null)
    setDescription('')
    setCategory('seller_conduct')
  }

  function onKeyDown(event: ReactKeyboardEvent<HTMLDivElement>) {
    if (event.key === 'Escape') {
      event.stopPropagation()
      close()
      return
    }
    if (event.key !== 'Tab' || !dialogRef.current) return
    const focusable = Array.from(dialogRef.current.querySelectorAll<HTMLElement>(
      'a[href], button:not([disabled]), textarea, select, input',
    ))
    if (!focusable.length) return
    const first = focusable[0]
    const last = focusable[focusable.length - 1]
    if (event.shiftKey && document.activeElement === first) {
      event.preventDefault()
      last?.focus()
    } else if (!event.shiftKey && document.activeElement === last) {
      event.preventDefault()
      first?.focus()
    }
  }

  async function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault()
    const trimmed = description.trim()
    if (trimmed.length < 10) {
      setError('Tell us what happened in at least 10 characters.')
      return
    }
    setPending(true)
    setError(null)
    const result = await webFetch<{ id: string; message?: string }>(`/api/stores/${storeId}/reports`, {
      method: 'POST',
      body: { category, description: trimmed },
      idempotencyKey: newKey(),
    })
    setPending(false)
    if (!result.ok) {
      setError(result.status === 401
        ? 'Sign in to BROKA from this store page, then try again.'
        : result.error.message)
      return
    }
    setSuccess(result.data.message ?? 'Thank you. The BROKA team will review this report.')
    setDescription('')
  }

  return (
    <>
      <button type="button" className={styles.reportButton} onClick={() => setOpen(true)}>
        <Icon name="alert" size={16} />
        <span>Report store owner</span>
      </button>
      {open && (
        <div className={styles.scrim} onClick={close}>
          <div
            ref={dialogRef}
            className={styles.dialog}
            role="dialog"
            aria-modal="true"
            aria-labelledby={titleId}
            onClick={(event) => event.stopPropagation()}
            onKeyDown={onKeyDown}
          >
            <header className={styles.header}>
              <div>
                <h2 id={titleId}>Report {storeName}</h2>
                <p>Report the store owner to BROKA&apos;s trust and safety team.</p>
              </div>
              <button ref={closeRef} type="button" className={styles.close} onClick={close} aria-label="Close report dialog">
                ×
              </button>
            </header>
            {success ? (
              <div className={styles.body}>
                <p role="status" className={styles.success}>{success}</p>
                <p className={styles.note}>You can follow the outcome in your BROKA account&apos;s Feedback &amp; complaints screen.</p>
                <div className={styles.actions}>
                  <button type="button" className={styles.primary} onClick={close}>Done</button>
                </div>
              </div>
            ) : (
              <form className={styles.body} onSubmit={submit}>
                <p className={styles.note}>
                  Your report is private to the review team. It is not a finding against the owner.
                </p>
                <label className={styles.field}>
                  <span className={styles.label}>What is the concern?</span>
                  <select className={styles.select} value={category} onChange={(event) => setCategory(event.target.value as typeof category)}>
                    {CATEGORIES.map((option) => <option key={option.value} value={option.value}>{option.label}</option>)}
                  </select>
                </label>
                <label className={styles.field}>
                  <span className={styles.label}>What happened?</span>
                  <textarea
                    className={styles.textarea}
                    value={description}
                    onChange={(event) => setDescription(event.target.value)}
                    rows={6}
                    minLength={10}
                    maxLength={5000}
                    required
                    placeholder="Describe what happened, including any listing, message or payment involved."
                  />
                  <span className={styles.hint}>10–5,000 characters. Do not include passwords, PINs or one-time codes.</span>
                </label>
                {error ? <p role="alert" className={styles.error}>{error}</p> : null}
                <div className={styles.actions}>
                  <button type="button" className={styles.secondary} onClick={close}>Cancel</button>
                  <button type="submit" className={styles.primary} disabled={pending || description.trim().length < 10}>
                    {pending ? 'Sending…' : 'Send report'}
                  </button>
                </div>
              </form>
            )}
          </div>
        </div>
      )}
    </>
  )
}
