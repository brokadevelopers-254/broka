'use client'

import { usePathname } from 'next/navigation'
import { useEffect, useRef, useState } from 'react'

import { asset } from '@/lib/links'

/**
 * Pages where the buyer reads and types - a conversation, the cart's
 * checkout, their orders - keep the background still: the drifting
 * particles redraw every frame behind the text, and on a phone that costs
 * the battery and smoothness the typing needs.
 */
export function calmBackground(pathname: string | null): boolean {
  return /^\/store\/(?:[^/]+\/(?:messages|cart)|orders?|account|seller)(?:\/|$)/.test(pathname ?? '')
}

export function BrandBackground() {
  const canvasRef = useRef<HTMLCanvasElement>(null)
  const videoRef = useRef<HTMLVideoElement>(null)
  const [reducedMotion, setReducedMotion] = useState(false)
  const calm = calmBackground(usePathname())
  const still = reducedMotion || calm

  useEffect(() => {
    const query = window.matchMedia('(prefers-reduced-motion: reduce)')
    const update = () => setReducedMotion(query.matches)
    update()
    query.addEventListener('change', update)
    return () => query.removeEventListener('change', update)
  }, [])

  // Arriving on a calm page from a store page, the loop is already playing:
  // stop it there, and start it again on the way back.
  useEffect(() => {
    const video = videoRef.current
    if (!video) return
    if (still) video.pause()
    else void video.play().catch(() => {})
  }, [still])

  useEffect(() => {
    if (still) return
    const canvas = canvasRef.current
    const context = canvas?.getContext('2d')
    if (!canvas || !context) return

    type Particle = { x: number; y: number; vx: number; vy: number; radius: number; alpha: number; hue: number; phase: number }
    let particles: Particle[] = []
    let width = 0
    let height = 0
    let dpr = 1
    let frame = 0
    let last = performance.now()
    const pointer = { x: -1000, y: -1000, active: false }
    const random = (min: number, max: number) => min + Math.random() * (max - min)
    const onPointerMove = (event: PointerEvent) => {
      if (event.pointerType === 'touch') return
      pointer.x = event.clientX
      pointer.y = event.clientY
      pointer.active = true
    }
    const onPointerLeave = () => {
      pointer.active = false
    }
    const resize = () => {
      const rect = canvas.getBoundingClientRect()
      dpr = Math.min(window.devicePixelRatio || 1, window.innerWidth < 760 ? 1.35 : 1.6)
      width = Math.max(1, rect.width)
      height = Math.max(1, rect.height)
      canvas.width = Math.round(width * dpr)
      canvas.height = Math.round(height * dpr)
      context.setTransform(dpr, 0, 0, dpr, 0, 0)
      const count = Math.round(Math.min(105, Math.max(34, (width * height) / 18500)))
      particles = Array.from({ length: count }, () => ({
        x: random(0, width), y: random(0, height), vx: random(-0.08, 0.08), vy: random(-0.07, 0.07),
        radius: random(0.7, 1.8), alpha: random(0.18, 0.55), hue: Math.random() > 0.62 ? 205 : 260, phase: random(0, Math.PI * 2),
      }))
    }
    const draw = (now: number) => {
      const delta = Math.min(32, now - last)
      last = now
      const seconds = now / 1000
      context.clearRect(0, 0, width, height)
      for (const particle of particles) {
        let glow = 0
        let hoverHue = particle.hue
        if (pointer.active) {
          const dx = particle.x - pointer.x
          const dy = particle.y - pointer.y
          const distance = Math.sqrt(dx * dx + dy * dy)
          if (distance < 150 && distance > 0.001) {
            const force = (1 - distance / 150) * 0.16
            particle.vx += (dx / distance) * force
            particle.vy += (dy / distance) * force
            glow = 1 - distance / 150
            const palettePosition = Math.max(0, Math.min(1, pointer.x / Math.max(1, width)))
            hoverHue = 260 - palettePosition * 70
          }
        }

        particle.vx *= 0.985
        particle.vy *= 0.985
        particle.x += particle.vx * delta
        particle.y += particle.vy * delta
        if (particle.x < -8) particle.x = width + 8
        if (particle.x > width + 8) particle.x = -8
        if (particle.y < -8) particle.y = height + 8
        if (particle.y > height + 8) particle.y = -8
        const pulse = 0.82 + Math.sin(seconds * 0.55 + particle.phase) * 0.18
        const alpha = Math.min(0.85, particle.alpha * pulse + glow * 0.28)
        const radius = particle.radius + glow * 1.6
        const hue = particle.hue + (hoverHue - particle.hue) * glow * 0.82
        const saturation = 88 + glow * 12
        const lightness = 62 + glow * 12
        const gradient = context.createRadialGradient(particle.x, particle.y, 0, particle.x, particle.y, radius * 5.5)
        gradient.addColorStop(0, `hsla(${hue}, ${saturation}%, ${lightness + 16}%, ${alpha})`)
        gradient.addColorStop(0.28, `hsla(${hue}, ${saturation}%, ${lightness}%, ${alpha * 0.42})`)
        gradient.addColorStop(1, `hsla(${hue}, ${saturation}%, ${lightness - 2}%, 0)`)
        context.fillStyle = gradient
        context.beginPath()
        context.arc(particle.x, particle.y, radius * 5.5, 0, Math.PI * 2)
        context.fill()
      }
      for (let i = 0; i < particles.length; i += 1) {
        for (let j = i + 1; j < particles.length; j += 1) {
          const a = particles[i]!
          const b = particles[j]!
          const distance = Math.hypot(a.x - b.x, a.y - b.y)
          if (distance > 145) continue
          context.strokeStyle = `rgba(129, 117, 255, ${(1 - distance / 145) * 0.075})`
          context.lineWidth = 0.7
          context.beginPath()
          context.moveTo(a.x, a.y)
          context.lineTo(b.x, b.y)
          context.stroke()
        }
      }
      frame = requestAnimationFrame(draw)
    }
    resize()
    frame = requestAnimationFrame(draw)
    window.addEventListener('resize', resize)
    window.addEventListener('pointermove', onPointerMove, { passive: true })
    window.addEventListener('pointerleave', onPointerLeave, { passive: true })
    return () => {
      cancelAnimationFrame(frame)
      window.removeEventListener('resize', resize)
      window.removeEventListener('pointermove', onPointerMove)
      window.removeEventListener('pointerleave', onPointerLeave)
    }
  }, [still])

  return (
    <div className="brand-background" aria-hidden="true" data-calm={calm || undefined}>
      <video
        ref={videoRef}
        className="brand-background-video"
        autoPlay={!still}
        loop
        muted
        playsInline
        preload="none"
        poster={asset('/broka-bg-mobile-poster.webp')}
      >
        <source media="(min-width: 760px)" src={asset('/broka-bg-desktop.mp4')} type="video/mp4" />
        <source src={asset('/broka-bg-mobile.mp4')} type="video/mp4" />
      </video>
      {!still && <canvas ref={canvasRef} className="brand-background-particles" />}
      {still && (
        <picture className="brand-background-poster">
          <source media="(min-width: 760px)" srcSet={asset('/broka-bg-desktop-poster.webp')} />
          <img src={asset('/broka-bg-mobile-poster.webp')} alt="" />
        </picture>
      )}
    </div>
  )
}
