'use client'

import { useRouter } from 'next/navigation'
import { useEffect, useId, useRef, useState, type FormEvent, type KeyboardEvent as ReactKeyboardEvent } from 'react'

import { newKey, webFetch } from '@/lib/web-api'

import { Icon } from './Icon'
import styles from './store-review-form.module.css'

const STAR_VALUES = [1, 2, 3, 4, 5] as const

export function StoreReviewForm({
  storeId,
  storeName,
  label = 'Write a review',
  variant = 'default',
}: {
  storeId: string
  storeName: string
  label?: string
  variant?: 'default' | 'inline'
}) {
  const [open, setOpen] = useState(false)
  const [rating, setRating] = useState<number>(0)
  const [comment, setComment] = useState('')
  const [pending, setPending] = useState(false)
  const [error, setError] = useState<string | null>(null)
  const [success, setSuccess] = useState<string | null>(null)
  const router = useRouter()
  const dialogRef = useRef<HTMLDivElement>(null)
  // One key per review draft (kept across retries on a flaky connection),
  // replaced when a new review dialog is opened or after a success.
  const idempotencyKeyRef = useRef<string | null>(null)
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
    idempotencyKeyRef.current = null
    setOpen(false)
    setRating(0)
    setComment('')
    setError(null)
    setSuccess(null)
  }

  function onKeyDown(event: ReactKeyboardEvent<HTMLDivElement>) {
    if (event.key === 'Escape') {
      event.stopPropagation()
      close()
    }
  }

  async function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault()
    if (pending) return
    if (rating < 1 || rating > 5) {
      setError('Pick a star rating from 1 to 5.')
      return
    }
    const trimmed = comment.trim()
    setPending(true)
    setError(null)
    idempotencyKeyRef.current ??= newKey()
    const result = await webFetch<{ id: string; message?: string }>(`/api/stores/${storeId}/reviews`, {
      method: 'POST',
      body: { rating, comment: trimmed },
      idempotencyKey: idempotencyKeyRef.current,
    })
    setPending(false)
    if (!result.ok) {
      if (result.status === 401) {
        setError('Sign in to BROKA from this store page, then try again.')
      } else {
        setError(result.error.message)
      }
      return
    }
    idempotencyKeyRef.current = null
    setSuccess(result.data.message ?? 'Thanks — your review has been submitted.')
    setComment('')
    setRating(0)
    router.refresh()
  }

  return (
    <>
      <button
        type="button"
        className={variant === 'inline' ? styles.triggerInline : styles.trigger}
        onClick={() => setOpen(true)}
      >
        <Icon name="star" size={variant === 'inline' ? 15 : 16} />
        <span>{label}</span>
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
                <h2 id={titleId}>Review {storeName}</h2>
                <p>Share your experience if you have chatted with or bought from this seller.</p>
              </div>
              <button ref={closeRef} type="button" className={styles.close} onClick={close} aria-label="Close review dialog">
                ×
              </button>
            </header>
            {success ? (
              <div className={styles.body}>
                <p role="status" className={styles.success}>{success}</p>
                <div className={styles.actions}>
                  <button type="button" className={styles.primary} onClick={close}>Done</button>
                </div>
              </div>
            ) : (
              <form className={styles.body} onSubmit={submit}>
                <p className={styles.note}>
                  Reviews are open to buyers who have had a conversation or completed a deal with this store.
                </p>
                <div className={styles.field}>
                  <span className={styles.label}>Your rating</span>
                  <div className={styles.stars} role="radiogroup" aria-label="Star rating">
                    {STAR_VALUES.map((value) => {
                      const active = value <= rating
                      return (
                        <button
                          key={value}
                          type="button"
                          role="radio"
                          aria-checked={rating === value}
                          aria-label={`${value} ${value === 1 ? 'star' : 'stars'}`}
                          className={`${styles.starButton} ${active ? styles.starActive : ''}`}
                          onClick={() => setRating(value)}
                        >
                          <Icon name="star" size={24} />
                        </button>
                      )
                    })}
                  </div>
                </div>
                <label className={styles.field}>
                  <span className={styles.label}>Comment (optional)</span>
                  <textarea
                    className={styles.textarea}
                    value={comment}
                    onChange={(event) => setComment(event.target.value)}
                    rows={4}
                    maxLength={1000}
                    placeholder="How was the seller's communication, response time, or item quality?"
                  />
                  <span className={styles.hint}>{comment.length}/1000</span>
                </label>
                {error ? <p role="alert" className={styles.error}>{error}</p> : null}
                <div className={styles.actions}>
                  <button type="button" className={styles.secondary} onClick={close}>Cancel</button>
                  <button type="submit" className={styles.primary} disabled={pending || rating < 1}>
                    {pending ? 'Submitting…' : 'Submit review'}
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
