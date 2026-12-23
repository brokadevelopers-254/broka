// @vitest-environment jsdom
import { fireEvent, render, screen, waitFor } from '@testing-library/react'
import { afterEach, describe, expect, it, vi } from 'vitest'

import { StoreDistance } from './StoreDistance'

afterEach(() => {
  vi.restoreAllMocks()
  vi.unstubAllGlobals()
})

function stubGeolocation(latitude: number, longitude: number) {
  Object.defineProperty(navigator, 'permissions', {
    configurable: true,
    value: { query: vi.fn(async () => ({ state: 'prompt' })) },
  })
  Object.defineProperty(navigator, 'geolocation', {
    configurable: true,
    value: {
      getCurrentPosition: vi.fn((ok: PositionCallback) => {
        ok({ coords: { latitude, longitude } } as GeolocationPosition)
      }),
    },
  })
}

describe('StoreDistance', () => {
  it('labels a distance to approximate public coordinates with ≈ and no metre precision', async () => {
    // ~0.35 km from (-1.286, 36.817) to (-1.29, 36.82), an approx_* area point.
    stubGeolocation(-1.286, 36.817)
    render(<StoreDistance lat={-1.29} lng={36.82} approximate />)
    fireEvent.click(screen.getByRole('button', { name: /Show distance from you/i }))
    await waitFor(() => expect(screen.getByTestId('store-distance').textContent).toContain('≈'))
    expect(screen.getByTestId('store-distance').textContent).not.toMatch(/\d+\s*m away/)
  })

  it('keeps exact distance unmarked when measuring to an exact pin', async () => {
    // ~1.11 km north of start point.
    stubGeolocation(-1.286, 36.817)
    render(<StoreDistance lat={-1.276} lng={36.817} approximate={false} />)
    fireEvent.click(screen.getByRole('button', { name: /Show distance from you/i }))
    await waitFor(() => expect(screen.getByTestId('store-distance')).toBeTruthy())
    expect(screen.getByTestId('store-distance').textContent).not.toContain('≈')
    expect(screen.getByTestId('store-distance').textContent).toContain('km away')
  })
})
