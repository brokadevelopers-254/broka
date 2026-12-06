'use client'

// BROKA's escrow explainer: a 1:15 video on how escrow works, shown as a
// large preview card wherever a buyer decides how to pay (EscrowBox.tsx: the
// store's details, the cart, a product page) and before they shop
// (StoreLanding.tsx).
//
// THE VIDEO IS NOT HOSTED HERE, AND IS NOT LOADED UNTIL ASKED FOR. The card
// is a picture from BROKA's video host (lib/safety.ts, ESCROW_EXPLAINER), a
// play button and the length: about 50 KB. The video itself - 19.8 MB - is
// requested only when someone presses play, which replaces the picture with
// the browser's own <video>, in the same 16:9 frame, and starts it. A page
// that is only looked at costs no video data at all; this used to load the
// start of the file whenever the player was on the page (0.5-0.75 MB per
// view, measured in Chrome), and 1.3 MB or more once a folded row was opened.
//
// Nothing plays by itself. The one `play()` is the press: it runs inside the
// click (flushSync puts the <video> in the page before the handler returns),
// because iOS Safari lets a page start a video only from a gesture it is
// still handling, and a play() called from an effect afterwards is refused.
//
// The frame is 16:9 and the picture and the video are both `contain`ed in it:
// the video's captions are in its picture, and a crop would cut words. The
// card takes the width of whatever holds it - no cap of its own - and its
// height from the ratio, so a phone gets a card as wide as its column and a
// desktop a large one. If the picture is not there (it is a separate object
// on the video host) the <img> is taken out, and the frame's own gradient shows
// behind the play button: left in, a broken <img> that has a box draws its
// broken-image mark in the corner of the card, which Chrome did while the
// picture was not yet uploaded.
//
// No link lives in here, on purpose: the escrow box's only links are the
// services' own sites (components.test.tsx, "Pay with escrow"), and a link to
// anywhere else in that box is the shape of a scam link. The words on the
// card say nothing about money either - the box around it already does, in
// words a test pins - because this video is a lesson, not a promise.
import { useEffect, useRef, useState } from 'react'
import { flushSync } from 'react-dom'

import { ESCROW_EXPLAINER } from '@/lib/safety'

import { Icon } from './Icon'
import styles from './EscrowExplainerVideo.module.css'

export function EscrowExplainerVideo({
  title = 'How escrow works',
  note = 'A short video from BROKA',
  className,
}: {
  /** The line under the picture. */
  title?: string
  /** And the smaller one below it. */
  note?: string
  /** Layout from the page that places it: a margin, never a size. */
  className?: string
}) {
  const [playing, setPlaying] = useState(false)
  const [failed, setFailed] = useState(false)
  const [pictureFailed, setPictureFailed] = useState(false)
  const video = useRef<HTMLVideoElement>(null)
  const picture = useRef<HTMLImageElement>(null)

  // The picture is in the page's HTML, so on a 404 or a dead link the browser
  // can give up on it before React is listening for `onError`; the element
  // still knows. (`complete` with no width is a broken image; one still being
  // fetched is not `complete`, so a slow picture is not mistaken for a missing one.)
  useEffect(() => {
    const img = picture.current
    if (img && img.complete && img.naturalWidth === 0) setPictureFailed(true)
  }, [])

  function play() {
    flushSync(() => setPlaying(true))
    const player = video.current
    if (!player) return
    // The press replaced the button the visitor had focused: keep a keyboard
    // or a screen reader on the player instead of dropping to the page's top.
    player.focus()
    // A browser that won't start it (data saver, an autoplay policy) still
    // shows the controls, so the visitor presses play there. Older browsers
    // return nothing from play().
    const started: Promise<void> | undefined = player.play()
    if (started && typeof started.catch === 'function') started.catch(() => {})
  }

  return (
    <figure className={`${styles.card} ${className ?? ''}`} data-testid="escrow-explainer">
      <div className={styles.frame}>
        {playing ? (
          // No `autoPlay`, `muted` or `loop`, and no `crossOrigin`: the video
          // host sends no CORS headers, and asking for them would make the
          // browser refuse a file it can play perfectly well.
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
        ) : (
          <button
            type="button"
            className={styles.poster}
            onClick={play}
            aria-label={`Play the escrow explainer video, ${ESCROW_EXPLAINER.lengthSpoken}`}
          >
            {/* Decorative: the button says what it is. A missing file is taken
                out, leaving the frame's own gradient. */}
            {!pictureFailed && (
              // eslint-disable-next-line @next/next/no-img-element
              <img
                ref={picture}
                className={styles.thumb}
                src={ESCROW_EXPLAINER.thumbnailUrl}
                width={ESCROW_EXPLAINER.thumbnailWidth}
                height={ESCROW_EXPLAINER.thumbnailHeight}
                alt=""
                loading="lazy"
                decoding="async"
                draggable={false}
                onError={() => setPictureFailed(true)}
              />
            )}
            <span className={styles.shade} aria-hidden="true" />
            <span className={styles.playMark} aria-hidden="true">
              <Icon name="play" size={30} />
            </span>
            <span className={styles.duration} aria-hidden="true">
              {ESCROW_EXPLAINER.length}
            </span>
          </button>
        )}
      </div>
      <figcaption className={styles.caption}>
        <strong>{title}</strong>
        <small>{note}</small>
      </figcaption>
      {failed && (
        <p className={styles.failed} role="status" data-testid="escrow-explainer-failed">
          The video could not be loaded just now. Reload the page to try again.
        </p>
      )}
    </figure>
  )
}
