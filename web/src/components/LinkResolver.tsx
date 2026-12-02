'use client'

// Where a text's link goes: /store/order/<reference> and
// /store/account/chat/<code>. The link itself opens nothing - a text can be
// read over a shoulder or forwarded - so the page asks this site who is
// signed in, then asks BROKA where that account's own page for the order or
// conversation is (the buyer's, or the store's), and goes there. Anyone who
// is not one of its two people is told so, and shown nothing of it.
import Link from 'next/link'
import { useRouter } from 'next/navigation'
import { useEffect, useState } from 'react'

import { notificationsPath } from '@/lib/notifications'
import { useSession } from '@/lib/session-client'
import { webFetch } from '@/lib/web-api'

import styles from './orders.module.css'
import { SignInPanel } from './SignInPanel'

export function LinkResolver({ kind, value }: { kind: 'order' | 'chat'; value: string }) {
  const session = useSession()
  const router = useRouter()
  const [problem, setProblem] = useState<string | null>(null)
  const [target, setTarget] = useState<string | null>(null)
  const signedIn = session.status === 'signed_in'
  const userId = signedIn ? session.user.id : null

  useEffect(() => {
    if (!signedIn) return
    let live = true
    const api = kind === 'order'
      ? `/api/stores/links/order/${encodeURIComponent(value)}`
      : `/api/stores/links/chat/${encodeURIComponent(value)}`
    void webFetch<{ path: string | null }>(api).then((r) => {
      if (!live) return
      // Only a page of this site's store pages - never another address.
      if (r.ok && r.data.path && r.data.path.startsWith('/store/') && !r.data.path.startsWith('//')) {
        setProblem(null)
        setTarget(r.data.path)
      } else if (r.ok || r.status === 404) {
        setTarget(null)
        setProblem(
          kind === 'order'
            ? 'This order isn’t on the account you’re signed in with. Sign in with the number the text came to.'
            : 'This conversation isn’t on the account you’re signed in with. Sign in with the number the text came to.',
        )
      } else setProblem(r.error.message)
    })
    return () => {
      live = false
    }
    // userId: a different account signing in on the page asks again.
  }, [signedIn, userId, kind, value])

  useEffect(() => {
    if (target) router.replace(target)
  }, [target, router])

  if (session.status === 'loading') return <p className={styles.muted}>Opening…</p>
  if (session.status === 'signed_out') {
    return (
      <SignInPanel
        title={kind === 'order' ? 'Sign in to see this order' : 'Sign in to see this conversation'}
        lead="Use the phone number the text came to. We'll text you a code - no app or password needed."
      />
    )
  }
  if (problem) {
    return (
      <div className={styles.panel} role="alert">
        <p className={styles.error}>{problem}</p>
        <Link href={notificationsPath} className={styles.linkish}>
          See your updates
        </Link>
      </div>
    )
  }
  return <p className={styles.muted}>Opening {kind === 'order' ? 'your order' : 'the conversation'}…</p>
}
