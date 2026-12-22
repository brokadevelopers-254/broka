// @vitest-environment jsdom
import { fireEvent, render, screen } from '@testing-library/react'
import { afterEach, describe, expect, it, vi } from 'vitest'

import { StoreOwnerReport } from './StoreOwnerReport'

function openDialog() {
  render(<StoreOwnerReport storeId="s1" storeName="Clanix" />)
  fireEvent.click(screen.getByRole('button', { name: 'Report store owner' }))
  return screen.getByRole('dialog')
}

function description(value: string) {
  fireEvent.change(screen.getByPlaceholderText(/Describe what happened/), { target: { value } })
}

afterEach(() => vi.unstubAllGlobals())

describe('StoreOwnerReport', () => {
  it('sends a signed-in report with the page header and an idempotency key', async () => {
    const fetchMock = vi.fn(async (input: RequestInfo | URL, init?: RequestInit) => {
      void input
      void init
      return new Response(
        JSON.stringify({ id: 'r1', message: 'Thank you. The BROKA team will review this report.' }),
        { status: 201, headers: { 'Content-Type': 'application/json' } },
      )
    })
    vi.stubGlobal('fetch', fetchMock)
    openDialog()

    description('The owner asked me to pay outside BROKA.')
    fireEvent.click(screen.getByRole('button', { name: 'Send report' }))

    expect((await screen.findByRole('status')).textContent).toContain('The BROKA team will review this report.')
    const [path, init] = fetchMock.mock.calls[0]!
    expect(path).toBe('/api/stores/s1/reports')
    expect(init?.method).toBe('POST')
    const headers = new Headers(init?.headers)
    expect(headers.get('X-Broka-Web')).toBe('1')
    expect(headers.get('Content-Type')).toBe('application/json')
    expect(headers.get('X-Idempotency-Key')).toBeTruthy()
    expect(JSON.parse(String(init?.body))).toEqual({
      category: 'seller_conduct',
      description: 'The owner asked me to pay outside BROKA.',
    })
  })

  it('requires a real description and shows sign-in errors', async () => {
    vi.stubGlobal('fetch', vi.fn(async () => new Response(
      JSON.stringify({ error: { code: 'SIGNED_OUT', message: 'Sign in to continue.' } }),
      { status: 401, headers: { 'Content-Type': 'application/json' } },
    )))
    openDialog()
    expect((screen.getByRole('button', { name: 'Send report' }) as HTMLButtonElement).disabled).toBe(true)

    description('short')
    expect((screen.getByRole('button', { name: 'Send report' }) as HTMLButtonElement).disabled).toBe(true)
    description('The owner asked for an off-platform payment.')
    fireEvent.click(screen.getByRole('button', { name: 'Send report' }))

    expect((await screen.findByRole('alert')).textContent).toContain('Sign in to BROKA from this store page, then try again.')
  })
})
