'use client'

import { useEffect, useRef, useState } from 'react'

import styles from './store-landing.module.css'

export interface HeroSlide {
  src: string
  srcSet?: string
  label: string
}

const AUTO_ADVANCE_MS = 4500

export function HeroCarousel({
  slides,
  className,
  showLabel = false,
}: {
  slides: HeroSlide[]
  className?: string
  showLabel?: boolean
}) {
  const [active, setActive] = useState(0)
  const [paused, setPaused] = useState(false)
  const touchStartX = useRef<number | null>(null)
  const count = slides.length
  const safeActive = count > 0 ? active % count : 0

  useEffect(() => {
    if (count < 2 || paused) return
    if (typeof window === 'undefined') return
    const reduced = window.matchMedia?.('(prefers-reduced-motion: reduce)').matches
    if (reduced) return

    const id = window.setInterval(() => {
      setActive((prev) => (prev + 1) % count)
    }, AUTO_ADVANCE_MS)
    return () => window.clearInterval(id)
  }, [count, paused])

  if (count === 0) return null

  const go = (next: number) => {
    setActive((next + count) % count)
  }

  return (
    <div
      className={`${styles.carousel} ${className ?? ''}`.trim()}
      data-hero-carousel
      onMouseEnter={() => setPaused(true)}
      onMouseLeave={() => setPaused(false)}
      onFocus={() => setPaused(true)}
      onBlur={() => setPaused(false)}
      onTouchStart={(e) => {
        setPaused(true)
        touchStartX.current = e.touches[0]?.clientX ?? null
      }}
      onTouchEnd={(e) => {
        const start = touchStartX.current
        const end = e.changedTouches[0]?.clientX ?? null
        touchStartX.current = null
        if (start != null && end != null && count > 1) {
          const delta = end - start
          if (Math.abs(delta) > 40) {
            go(delta < 0 ? safeActive + 1 : safeActive - 1)
          }
        }
        setPaused(false)
      }}
    >
      <div
        className={styles.carouselTrack}
        style={{ transform: `translate3d(-${safeActive * 100}%, 0, 0)` }}
      >
        {slides.map((slide, idx) => (
          <div
            key={`${slide.src}-${idx}`}
            className={styles.carouselSlide}
            aria-hidden={idx !== safeActive}
          >
            {/* eslint-disable-next-line @next/next/no-img-element */}
            <img
              src={slide.src}
              srcSet={slide.srcSet}
              sizes="(max-width: 900px) 100vw, 62vw"
              alt=""
              fetchPriority={idx === 0 ? 'high' : undefined}
              loading={idx === 0 ? undefined : 'eager'}
              className={styles.carouselImg}
            />
          </div>
        ))}
      </div>

      {showLabel && slides[safeActive]?.label && (
        <span className={styles.carouselLabel} data-carousel-label>
          {slides[safeActive].label}
        </span>
      )}

      {count > 1 && (
        <div className={styles.carouselDots} role="group" aria-label="Featured hero slides">
          {slides.map((slide, idx) => (
            <button
              key={`dot-${slide.src}-${idx}`}
              type="button"
              className={styles.carouselDot}
              data-active={idx === safeActive || undefined}
              aria-label={`Show ${slide.label} (${idx + 1} of ${count})`}
              aria-pressed={idx === safeActive}
              onClick={(e) => {
                e.preventDefault()
                e.stopPropagation()
                go(idx)
              }}
            />
          ))}
        </div>
      )}
    </div>
  )
}
