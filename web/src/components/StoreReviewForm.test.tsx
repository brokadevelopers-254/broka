// @vitest-environment jsdom
import { fireEvent, render, screen } from '@testing-library/react'
import { afterEach, describe, expect, it, vi } from 'vitest'

import { StoreReviewForm } from './StoreReviewForm'

const refreshMock = vi.fn()
vi.mock('next/navigation', () => ({ useRouter: () => ({ refresh: refreshMock }) }))

afterEach(() => {
  vi.unstubAllGlobals()
  vi.clearAllMocks()
})

describe('StoreReviewForm', () => {
  it('submits a star rating and comment to the store reviews endpoint', async () => {
    const fetchMock = vi.fn(async (_input: RequestInfo | URL, _init?: RequestInit) => {
      void _input; void _init
      return new Response(
      JSON.stringify({ id: 'rev-1', message: 'Thanks — your review has been submitted.' }),
      { status: 201, headers: { 'Content-Type': 'application/json' } },
    )
    })
    vi.stubGlobal('fetch', fetchMock)

    render(<StoreReviewForm storeId="s1" storeName="Clanix" />)
    fireEvent.click(screen.getByRole('button', { name: 'Write a review' }))
    fireEvent.click(screen.getByRole('radio', { name: '5 stars' }))
    fireEvent.change(screen.getByPlaceholderText(/How was the seller/i), { target: { value: 'Quick replies and helpful.' } })
    fireEvent.click(screen.getByRole('button', { name: 'Submit review' }))

    expect((await screen.findByRole('status')).textContent).toContain('submitted')
    const [path, init] = fetchMock.mock.calls[0]!
    expect(path).toBe('/api/stores/s1/reviews')
    expect(init?.method).toBe('POST')
    expect(JSON.parse(String(init?.body))).toEqual({ rating: 5, comment: 'Quick replies and helpful.' })
  })

  it('shows a clear message when the visitor is signed out', async () => {
    vi.stubGlobal('fetch', vi.fn(async () => new Response(
      JSON.stringify({ error: { code: 'SIGNED_OUT', message: 'Sign in.' } }),
      { status: 401, headers: { 'Content-Type': 'application/json' } },
    )))

    render(<StoreReviewForm storeId="s1" storeName="Clanix" />)
    fireEvent.click(screen.getByRole('button', { name: 'Write a review' }))
    fireEvent.click(screen.getByRole('radio', { name: '4 stars' }))
    fireEvent.click(screen.getByRole('button', { name: 'Submit review' }))

    expect((await screen.findByRole('alert')).textContent).toContain('Sign in to BROKA')
  })
  it('reuses one idempotency key across retries and refreshes reviews on success', async () => {
    const fetchMock = vi.fn()
      .mockRejectedValueOnce(new Error('network down'))
      .mockResolvedValueOnce(new Response(
        JSON.stringify({ id: 'rev-2', message: 'Thanks — your review has been submitted.' }),
        { status: 201, headers: { 'Content-Type': 'application/json' } },
      ))
    vi.stubGlobal('fetch', fetchMock)

    render(<StoreReviewForm storeId="s1" storeName="Clanix" />)
    fireEvent.click(screen.getByRole('button', { name: 'Write a review' }))
    fireEvent.click(screen.getByRole('radio', { name: '4 stars' }))
    fireEvent.click(screen.getByRole('button', { name: 'Submit review' }))
    expect((await screen.findByRole('alert')).textContent).toContain("Couldn't reach BROKA")
    fireEvent.click(screen.getByRole('button', { name: 'Submit review' }))
    expect((await screen.findByRole('status')).textContent).toContain('submitted')

    expect(fetchMock).toHaveBeenCalledTimes(2)
    const key1 = new Headers(fetchMock.mock.calls[0]![1]?.headers).get('x-idempotency-key')
    const key2 = new Headers(fetchMock.mock.calls[1]![1]?.headers).get('x-idempotency-key')
    expect(key1).toBeTruthy()
    expect(key2).toBe(key1)
    expect(refreshMock).toHaveBeenCalledTimes(1)
  })

  it('shows the backend ineligibility or duplicate message instead of a generic failure', async () => {
    vi.stubGlobal('fetch', vi.fn(async () => new Response(
      JSON.stringify({ error: { code: 'HTTP_409', message: 'You have already reviewed this store' } }),
      { status: 409, headers: { 'Content-Type': 'application/json' } },
    )))
    render(<StoreReviewForm storeId="s1" storeName="Clanix" />)
    fireEvent.click(screen.getByRole('button', { name: 'Write a review' }))
    fireEvent.click(screen.getByRole('radio', { name: '5 stars' }))
    fireEvent.click(screen.getByRole('button', { name: 'Submit review' }))
    expect((await screen.findByRole('alert')).textContent).toBe('You have already reviewed this store')
    expect(refreshMock).not.toHaveBeenCalled()
  })
})
