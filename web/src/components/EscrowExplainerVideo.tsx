'use client'

// BROKA's escrow explainer: a 1:15 video on how escrow works, played where a
// buyer decides how to pay (EscrowBox.tsx) and before they shop
// (StoreLanding.tsx).
//
// THE VIDEO IS NOT HOSTED HERE. It plays from BROKA's own video host
// (lib/safety.ts, ESCROW_EXPLAINER): nothing is bundled into this site, and
// the browser reads the file itself, in its own <video>, with its own
// controls and full screen. No player library, no iframe, no request to the
// BROKA API.
//
// It never starts by itself. A phone on a data plan, a visitor on a bus, the
// buyer who only wanted the cart: sound and a 20 MB file are theirs to ask
// for. `preload="metadata"` asks the browser for the file's length and first
// frame, not the video, but how much that takes is the browser's call, and it
// is more than the head of the file. Measured in Chrome on the built site,
// never pressing play, of the file's 19.8 MB:
//   - the open player (store details), on every view of that page: 0.5-0.75
//     MB, then it stops - on a fast link and on a throttled 3G one;
//   - a folded row, once someone opens it: about 1.3 MB on a fast link, then
//     it stops; on the throttled link it was still climbing at 2 MB after 30 s.
// A folded row costs nothing until it is opened.
//
// Where there is room (the store details page) the player sits open. Where
// there isn't (the cart, a product page, a store's home), `fold` shows one
// row that opens it: the video is not even requested until it is opened, and
// closing the row removes the player, so it cannot keep playing out of sight.
//
// No link lives in here, on purpose: the escrow box's only links are the
// services' own sites (components.test.tsx, "Pay with escrow"), and a link to
// anywhere else in that box is the shape of a scam link. The words around the
// player say nothing about money either - the box around it already does, in
// words a test pins - because this video is a lesson, not a promise.
import { useEffect, useId, useRef, useState, type ReactNode } from 'react'

import { ESCROW_EXPLAINER } from '@/lib/safety'

import { Icon } from './Icon'
import styles from './EscrowExplainerVideo.module.css'

function Player({ testId, className }: { testId: string; className?: string }) {
  const [failed, setFailed] = useState(false)
  const video = useRef<HTMLVideoElement>(null)
  // The open player is in the page's HTML, so the browser starts fetching the
  // file before React has attached `onError`: on a slow or dead connection the
  // failure (seen at 69 ms in Chrome) is over before anything is listening,
  // and the page would show a broken player and say nothing. The element
  // still holds the error, so look once it is ours.
  useEffect(() => {
    if (video.current?.error) setFailed(true)
  }, [])
  return (
    <figure className={`${styles.player} ${className ?? ''}`} data-testid={testId}>
      <div className={styles.frame}>
        {/* No `autoPlay`, `muted` or `loop`, and no `crossOrigin`: the video
            host sends no CORS headers, and asking for them would make the
            browser refuse a file it can play perfectly well. */}
        <video
          ref={video}
          className={styles.video}
          src={ESCROW_EXPLAINER.url}
          controls
          playsInline
          preload="metadata"
          aria-label={`BROKA escrow explainer video, ${ESCROW_EXPLAINER.lengthSpoken}`}
          onError={() => setFailed(true)}
        >
          Your browser can&rsquo;t play this video.
        </video>
      </div>
      <figcaption className={styles.caption}>
        <span className={styles.length}>
          <Icon name="play" size={11} /> {ESCROW_EXPLAINER.length}
        </span>
        <span className={styles.captionText}>
          <strong>How escrow works</strong>
          <small>A short video from BROKA</small>
        </span>
      </figcaption>
      {failed && (
        <p className={styles.failed} role="status" data-testid="escrow-explainer-failed">
          The video could not be loaded just now. Reload the page to try again.
        </p>
      )}
    </figure>
  )
}

export function EscrowExplainerVideo({
  fold = false,
  title = 'Watch how escrow works',
  note = `${ESCROW_EXPLAINER.length} video from BROKA`,
  className,
  children,
}: {
  /** One row that opens the player, for a place short on room. */
  fold?: boolean
  /** The folded row's headline. */
  title?: string
  /** The line under it. */
  note?: string
  /** Layout from the page that places it: a margin, never a size. */
  className?: string
  /** Under the player once a folded row is open: where to go next. */
  children?: ReactNode
}) {
  const [open, setOpen] = useState(false)
  const bodyId = useId()

  if (!fold) return <Player testId="escrow-explainer" className={className} />

  return (
    <div className={`${styles.fold} ${className ?? ''}`} data-testid="escrow-explainer">
      <button
        type="button"
        className={styles.summary}
        aria-expanded={open}
        aria-controls={bodyId}
        onClick={() => setOpen((o) => !o)}
      >
        <span className={styles.play} aria-hidden="true">
          <Icon name="play" size={16} />
        </span>
        <span className={styles.summaryText}>
          <strong>{title}</strong>
          <small>{note}</small>
        </span>
        <Icon name="chevron" size={18} className={styles.chevron} />
      </button>
      <div id={bodyId} className={styles.foldBody} hidden={!open}>
        {open && (
          <>
            <Player testId="escrow-explainer-player" />
            {children}
          </>
        )}
      </div>
    </div>
  )
}
