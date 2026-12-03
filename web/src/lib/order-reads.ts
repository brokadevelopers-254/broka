'use client'

// Reading an order again while its page is open - and telling "the person
// looked" apart from "the page refreshed itself".
//
// Opening an order marks its updates read, and a read update is one the
// person has seen: the buyer's text about it is cancelled (backend
// store_orders/messages.SmsRule.unless_seen). The page also re-reads the
// order every 30 seconds while it is on screen, so the store's answer shows
// without a reload - and that background read used to mark the update read
// too. After checking out, the buyer lands on the order page; a store that
// answered while it was still open on a desktop, or on a phone whose screen
// had not gone off yet, had its acceptance text cancelled as "seen" a few
// seconds later, with nobody looking. Now only a read the person prompted -
// opening the page, coming back to the tab or the window, or acting on the
// order - counts as seeing it.
import { useCallback, useEffect, useRef, useState } from 'react'

/** The order's read path. `seen`: the person is looking at what it returns. */
export function orderReadPath(orderId: string, seen: boolean): string {
  return `/api/stores/orders/${encodeURIComponent(orderId)}${seen ? '?seen=1' : ''}`
}

export function useOrderReads(open: boolean, pollMs: number) {
  // Bumped to read the order again.
  const [reads, setReads] = useState(0)
  // Whether the next read is one the person prompted. The first one is: they
  // opened the page.
  const seen = useRef(true)

  /** Read again now, as the person looking: they came back, or acted. */
  const look = useCallback(() => {
    // Focus and visibility arrive together on coming back to a tab: one read.
    if (seen.current) return
    seen.current = true
    setReads((n) => n + 1)
  }, [])

  /** For the read about to go out: was it prompted? Asked once per read. */
  const takeSeen = useCallback(() => {
    const prompted = seen.current
    seen.current = false
    return prompted
  }, [])

  useEffect(() => {
    if (!open) return
    // The poll: what changed shows without a reload, read as not yet seen.
    const t = setInterval(() => {
      if (document.visibilityState === 'visible') setReads((n) => n + 1)
    }, pollMs)
    const onVisible = () => {
      if (document.visibilityState === 'visible') look()
    }
    document.addEventListener('visibilitychange', onVisible)
    window.addEventListener('focus', look)
    return () => {
      clearInterval(t)
      document.removeEventListener('visibilitychange', onVisible)
      window.removeEventListener('focus', look)
    }
  }, [open, pollMs, look])

  return { reads, look, takeSeen }
}
