// @vitest-environment jsdom
import { act, cleanup, fireEvent, render, screen } from '@testing-library/react'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'

import { HeroCarousel } from './HeroCarousel'

describe('HeroCarousel', () => {
  beforeEach(() => {
    vi.useFakeTimers()
    Object.defineProperty(window, 'matchMedia', {
      writable: true,
      value: vi.fn().mockImplementation((query: string) => ({
        matches: false,
        media: query,
        addEventListener: vi.fn(),
        removeEventListener: vi.fn(),
      })),
    })
  })

  afterEach(() => {
    cleanup()
    vi.useRealTimers()
  })

  it('auto-scrolls horizontally across slides and updates active dot', () => {
    render(
      <HeroCarousel
        slides={[
          { src: '/store-assets/category-heroes/other.webp', label: 'Other' },
          { src: '/store-assets/category-heroes/electronics.webp', label: 'Electronics' },
          { src: '/store-assets/category-heroes/fashion.webp', label: 'Fashion' },
        ]}
      />,
    )

    const dots = screen.getAllByRole('button')
    expect(dots).toHaveLength(3)
    expect(dots[0]!.getAttribute('aria-pressed')).toBe('true')

    act(() => {
      vi.advanceTimersByTime(4500)
    })
    expect(dots[1]!.getAttribute('aria-pressed')).toBe('true')

    act(() => {
      vi.advanceTimersByTime(4500)
    })
    expect(dots[2]!.getAttribute('aria-pressed')).toBe('true')

    fireEvent.click(dots[0]!)
    expect(dots[0]!.getAttribute('aria-pressed')).toBe('true')
  })

  it('omits pagination dots when only one slide is available', () => {
    render(
      <HeroCarousel
        slides={[{ src: '/store-assets/category-heroes/agriculture.webp', label: 'Agriculture' }]}
      />,
    )
    expect(screen.queryAllByRole('button')).toHaveLength(0)
  })

  it('does not auto-advance when prefers-reduced-motion is enabled', () => {
    Object.defineProperty(window, 'matchMedia', {
      writable: true,
      value: vi.fn().mockImplementation(() => ({
        matches: true,
        media: '(prefers-reduced-motion: reduce)',
        addEventListener: vi.fn(),
        removeEventListener: vi.fn(),
      })),
    })

    render(
      <HeroCarousel
        slides={[
          { src: '/store-assets/category-heroes/other.webp', label: 'Other' },
          { src: '/store-assets/category-heroes/electronics.webp', label: 'Electronics' },
        ]}
      />,
    )

    const dots = screen.getAllByRole('button')
    act(() => {
      vi.advanceTimersByTime(10000)
    })
    expect(dots[0]!.getAttribute('aria-pressed')).toBe('true')
  })
})
