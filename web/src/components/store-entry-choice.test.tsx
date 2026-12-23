import { fireEvent, render, screen, waitFor } from '@testing-library/react'
import { beforeEach, describe, expect, it, vi } from 'vitest'

import { StoreEntryChoice } from './StoreEntryChoice'

const baseProps = {
  storeSlug: 'clanix',
  storeName: 'Clanix',
  detailsPath: '/store/clanix/about',
  logo: null,
  initial: 'C',
  place: 'Juja, Kiambu',
  isVirtual: false,
  category: 'Electronics',
  verified: true,
  rating: 7.3,
  listingCount: 12,
}

describe('StoreEntryChoice', () => {
  beforeEach(() => {
    window.sessionStorage.clear()
    vi.spyOn(window, 'requestAnimationFrame').mockImplementation((cb) => {
      cb(0)
      return 1
    })
    Object.defineProperty(document, 'referrer', { value: '', configurable: true })
  })

  it('offers store details and store home on a fresh visit', async () => {
    render(<StoreEntryChoice {...baseProps} />)

    const dialog = await screen.findByRole('dialog')
    expect(dialog).toBeTruthy()
    expect(screen.getByRole('link', { name: /View store details/i }).getAttribute('href')).toBe('/store/clanix/about')
    expect(screen.getByRole('button', { name: /Go to store home/i })).toBeTruthy()
  })

  it('closes when choosing store home and remembers the choice for this session', async () => {
    const { unmount } = render(<StoreEntryChoice {...baseProps} />)
    await screen.findByRole('dialog')

    fireEvent.click(screen.getByRole('button', { name: /Go to store home/i }))
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull())
    expect(window.sessionStorage.getItem('broka-store-entry:clanix')).toBe('1')

    unmount()
    render(<StoreEntryChoice {...baseProps} />)
    expect(screen.queryByRole('dialog')).toBeNull()
  })

  it('remembers the choice when navigating to store details', async () => {
    render(<StoreEntryChoice {...baseProps} />)
    await screen.findByRole('dialog')

    fireEvent.click(screen.getByRole('link', { name: /View store details/i }))
    expect(window.sessionStorage.getItem('broka-store-entry:clanix')).toBe('1')
  })

  it('does not prompt when returning from another page inside the same store', () => {
    Object.defineProperty(document, 'referrer', {
      value: `${window.location.origin}/store/clanix/shop`,
      configurable: true,
    })

    render(<StoreEntryChoice {...baseProps} />)
    expect(screen.queryByRole('dialog')).toBeNull()
  })

  it('closes when pressing Escape', async () => {
    render(<StoreEntryChoice {...baseProps} />)
    await screen.findByRole('dialog')

    fireEvent.keyDown(window, { key: 'Escape' })
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull())
  })
})
