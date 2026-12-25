'use client'

// Zeno's Kenya Escrow visual reference card on the web storefront - the web
// twin of the app's ZenoVisualCard (zeno_visual_card.dart).
//
// Everything visual (image URL, title, checkpoints, next action, warnings and
// Back/Continue/interactive controls) comes from the backend manifest via
// `visual_guide`, already checked in lib/zeno-guide.ts. The image URL is
// re-checked here before it ever reaches an <img>: only https on
// media.broka.co.ke under /img/escrow_guides/, never a URL written by the model.
//
// Tapping buttons in this card never touches Kenya Escrow's site or money: each
// control sends its plain message ("Continue", "Back", ...) back into Zeno's
// conversation, exactly as in the app.
import { useEffect, useState } from 'react'
import { createPortal } from 'react-dom'

import {
  isTrustedVisualImageUrl,
  type VisualGuide,
  type VisualGuideAsset,
} from '@/lib/zeno-guide'

import { Icon } from './Icon'
import styles from './ZenoVisualCard.module.css'

const ZOOM_LEVELS = [1, 1.75, 2.5]

function VisualViewer({ asset, onClose }: { asset: VisualGuideAsset; onClose: () => void }) {
  const [zoomIdx, setZoomIdx] = useState(0)
  const zoom = ZOOM_LEVELS[zoomIdx]!

  useEffect(() => {
    // Capture phase on window (same reason as TransactionPrep): ZenoGuide itself
    // listens for Escape on document. Pressing Escape in the full-screen viewer
    // must close only the viewer, not throw the visitor out of their chat too.
    const onKey = (e: KeyboardEvent) => {
      if (e.key !== 'Escape') return
      e.stopImmediatePropagation()
      e.preventDefault()
      onClose()
    }
    window.addEventListener('keydown', onKey, true)
    const overflow = document.body.style.overflow
    document.body.style.overflow = 'hidden'
    return () => {
      window.removeEventListener('keydown', onKey, true)
      document.body.style.overflow = overflow
    }
  }, [onClose])

  return createPortal(
    <div
      className={styles.viewerScrim}
      role="dialog"
      aria-modal="true"
      aria-label={asset.title}
      data-testid="visual-image-viewer"
      onClick={onClose}
    >
      <div className={styles.viewerPanel} onClick={(e) => e.stopPropagation()}>
        <header className={styles.viewerHead}>
          <strong>{asset.title}</strong>
          <div className={styles.viewerTools}>
            <button
              type="button"
              className={styles.viewerButton}
              aria-label="Zoom out"
              disabled={zoomIdx === 0}
              onClick={() => setZoomIdx((i) => Math.max(0, i - 1))}
            >
              <Icon name="minus" size={16} />
            </button>
            <span className={styles.zoomLabel}>{Math.round(zoom * 100)}%</span>
            <button
              type="button"
              className={styles.viewerButton}
              aria-label="Zoom in"
              disabled={zoomIdx >= ZOOM_LEVELS.length - 1}
              onClick={() => setZoomIdx((i) => Math.min(ZOOM_LEVELS.length - 1, i + 1))}
            >
              <Icon name="plus" size={16} />
            </button>
            <button
              type="button"
              className={styles.viewerButton}
              aria-label="Close image viewer"
              data-testid="visual-viewer-close"
              onClick={onClose}
            >
              <Icon name="close" size={18} />
            </button>
          </div>
        </header>
        <div className={styles.viewerBody}>
          {/* eslint-disable-next-line @next/next/no-img-element */}
          <img
            src={asset.url}
            alt={asset.caption || asset.title}
            className={styles.viewerImg}
            style={{ width: `${zoom * 100}%` }}
            onClick={() => setZoomIdx((i) => (i === 0 ? 1 : 0))}
          />
        </div>
        <p className={styles.viewerHint}>Tap the image or use + / − to zoom, and scroll to inspect small text.</p>
      </div>
    </div>,
    document.body,
  )
}

function VisualImage({ asset }: { asset: VisualGuideAsset }) {
  const [loaded, setLoaded] = useState(false)
  const [failed, setFailed] = useState(false)
  const [retry, setRetry] = useState(0)
  const [viewerOpen, setViewerOpen] = useState(false)

  // Belt-and-braces: parseVisualGuide already enforced this, and a foreign URL
  // must never reach the DOM even if a caller hands us raw props in a test.
  const trusted = isTrustedVisualImageUrl(asset.url)

  return (
    <div className={styles.imageSection}>
      <div className={styles.imageFrame} style={{ aspectRatio: `${asset.width} / ${asset.height}` }}>
        {trusted && !failed && (
          // eslint-disable-next-line @next/next/no-img-element
          <img
            key={`${asset.id}-${retry}`}
            src={asset.url}
            alt={asset.caption || asset.title}
            className={styles.image}
            loading="lazy"
            decoding="async"
            data-testid="visual-card-image"
            onLoad={() => {
              setLoaded(true)
              setFailed(false)
            }}
            onError={() => {
              setFailed(true)
              setLoaded(false)
            }}
          />
        )}

        {!loaded && !failed && trusted && (
          <div className={styles.imageLoading} role="status" data-testid="visual-card-image-loading">
            <span className={styles.spinner} aria-hidden="true" />
            <span>Loading reference image…</span>
          </div>
        )}

        {(failed || !trusted) && (
          <div className={styles.imageFallback} role="status" data-testid="visual-card-image-fallback">
            <Icon name="alert" size={22} />
            <p>Reference image couldn&apos;t load. Your chat still works.</p>
            {trusted && (
              <button
                type="button"
                className={styles.retryButton}
                data-testid="visual-card-image-retry"
                onClick={() => {
                  setFailed(false)
                  setLoaded(false)
                  setRetry((r) => r + 1)
                }}
              >
                Retry image
              </button>
            )}
          </div>
        )}

        {loaded && !failed && (
          <button
            type="button"
            className={styles.imageTap}
            aria-label={`Inspect ${asset.title}`}
            data-testid="visual-card-image-tap"
            onClick={() => setViewerOpen(true)}
          />
        )}
      </div>
      <p className={styles.caption}>
        {asset.caption ? `${asset.caption} ` : ''}· Tap to inspect
      </p>
      {viewerOpen && trusted && <VisualViewer asset={asset} onClose={() => setViewerOpen(false)} />}
    </div>
  )
}

export function ZenoVisualCard({
  guide,
  onSend,
  disabled = false,
  showControls = false,
}: {
  guide: VisualGuide
  onSend: (message: string) => void
  disabled?: boolean
  showControls?: boolean
}) {
  const { asset } = guide
  const stageNumber = guide.stageIndex + 1
  return (
    <div className={styles.card} data-testid="zeno-visual-card" data-stage={guide.stage}>
      <div className={styles.stageHead}>
        <span className={styles.stageBadge}>{guide.stageLabel}{guide.transactionType ? ` · ${guide.transactionType}` : ''}</span>
        <span className={styles.stageCount}>Stage {stageNumber} of {guide.stageCount}</span>
      </div>
      <div className={styles.progress} aria-hidden="true">
        {Array.from({ length: guide.stageCount }, (_, i) => (
          <span
            key={i}
            data-state={i < guide.stageIndex ? 'done' : i === guide.stageIndex ? 'now' : 'next'}
          />
        ))}
      </div>

      {asset ? (
        <>
          <VisualImage asset={asset} />
          <h4 className={styles.title}>{asset.title}</h4>
          {asset.lookFor.length > 0 && (
            <div className={styles.block}>
              <p className={styles.blockLabel}>What to look for</p>
              <ul className={styles.lookList}>
                {asset.lookFor.map((item, i) => (
                  <li key={i}>
                    <span className={styles.tick} aria-hidden="true">
                      <Icon name="check" size={12} />
                    </span>
                    <span>{item}</span>
                  </li>
                ))}
              </ul>
            </div>
          )}
          {asset.nextAction && (
            <div className={styles.block}>
              <p className={styles.blockLabel}>What the next action means</p>
              <p className={styles.nextAction}>{asset.nextAction}</p>
            </div>
          )}
          {asset.warnings.length > 0 && (
            <div className={styles.warnings} data-testid="visual-card-warnings">
              {asset.warnings.map((w, i) => (
                <p key={i} className={styles.warning} data-testid="visual-card-warning">
                  <Icon name="info" size={14} />
                  <span>{w}</span>
                </p>
              ))}
            </div>
          )}
        </>
      ) : (
        <p className={styles.compactNote} data-testid="zeno-visual-compact">
          Staying on {guide.stageLabel} — the reference picture from earlier still applies, so it isn&apos;t repeated here.
        </p>
      )}

      {showControls && guide.controls.length > 0 && (
        <div className={styles.controls} data-testid="zeno-visual-controls">
          {guide.controls.map((c) => (
            <button
              key={c.id}
              type="button"
              className={
                c.id === 'continue'
                  ? `${styles.control} ${styles.controlPrimary}`
                  : c.id === 'back'
                    ? styles.controlSecondary
                    : styles.control
              }
              disabled={disabled}
              data-testid={`vg-${c.id}`}
              onClick={() => onSend(c.message)}
            >
              {c.label}
            </button>
          ))}
        </div>
      )}
      <p className={styles.footnote}>Reference guidance only — nothing here opens {guide.providerName} or moves money.</p>
    </div>
  )
}
