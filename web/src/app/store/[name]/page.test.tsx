import { render, screen } from '@testing-library/react'
import { beforeEach, describe, expect, it, vi } from 'vitest'

import { storeFixture } from '@/test/fixtures'

// Next's navigation helpers throw to stop rendering; here they say where the
// page sent the visitor instead.
class Navigated extends Error {
  constructor(readonly kind: string, readonly to?: string) {
    super(`${kind} ${to ?? ''}`)
  }
}
vi.mock('next/navigation', () => ({
  notFound: () => {
    throw new Navigated('notFound')
  },
  permanentRedirect: (to: string) => {
    throw new Navigated('permanentRedirect', to)
  },
  useRouter: () => ({ push: vi.fn() }),
}))

// Every reader the page could use, so one it should not use is seen being called.
const api = vi.hoisted(() => ({
  getStore: vi.fn(),
  getStoreCategories: vi.fn(),
  getStoreListings: vi.fn(),
  getStoreReviews: vi.fn(),
  getEscrowDirectory: vi.fn(),
}))
vi.mock('@/lib/api', () => api)

const { default: StorePage } = await import('./page')

const props = (name = 'clanix') => ({
  params: Promise.resolve({ name }),
  searchParams: Promise.resolve({}),
})

describe("a store's home page", () => {
  const fetchStub = vi.fn(async (input: RequestInfo | URL) => {
    void input
    return new Response(null, { status: 204 })
  })

  beforeEach(() => {
    for (const read of Object.values(api)) read.mockReset()
    api.getStore.mockResolvedValue(storeFixture())
    api.getStoreCategories.mockResolvedValue([])
    api.getStoreListings.mockResolvedValue([])
    api.getStoreReviews.mockResolvedValue(null)
    // The visit counter reports from an effect.
    fetchStub.mockClear()
    vi.stubGlobal('fetch', fetchStub)
  })

  it('offers the escrow explainer without asking the API for anything it did not ask for before', async () => {
    render(await StorePage(props()))

    // The explainer is on the page...
    expect(screen.getByTestId('escrow-explainer')).toBeTruthy()
    // ...and the loader still reads exactly what it did: the store, its
    // departments, two lists of products, and its reviews.
    expect(api.getStore).toHaveBeenCalledTimes(1)
    expect(api.getStoreCategories).toHaveBeenCalledTimes(1)
    expect(api.getStoreListings).toHaveBeenCalledTimes(2)
    expect(api.getStoreReviews).toHaveBeenCalledTimes(1)
    // The escrow directory is the cart's, the product page's and the details
    // page's; the explainer needs none of it.
    expect(api.getEscrowDirectory).not.toHaveBeenCalled()
    // Nor does the browser reach for it: the only request is the visit counter.
    expect(fetchStub.mock.calls.map(([input]) => String(input))).toEqual([expect.stringContaining('/visit')])
  })

  it('has no explainer to show for a store that is taking a break', async () => {
    api.getStore.mockResolvedValue(storeFixture({ is_active: false }))
    render(await StorePage(props()))
    expect(screen.queryByTestId('escrow-explainer')).toBeNull()
  })
})
