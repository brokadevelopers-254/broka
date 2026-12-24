import { fireEvent, render, screen, waitFor } from '@testing-library/react'
import { beforeEach, describe, expect, it, vi } from 'vitest'

import { directoryView } from '@/lib/escrow-providers'
import { mention, timelineOf, type ThreadMessage } from '@/lib/messages'
import type { Order } from '@/lib/orders'
import { resetSession } from '@/lib/session-client'
import { cardsFrom, threadFrom } from '@/lib/thread-shape'
import directoryFixture from '@/test/escrow-directory.json'
import { json, SIGNED_IN, stubFetch } from '@/test/fixtures'

import { EnquiryThread } from './EnquiryThread'
import { OrderRequestCard } from './OrderRequestCard'

vi.mock('next/navigation', () => ({ useRouter: () => ({ push: vi.fn(), replace: vi.fn() }) }))

const providers = directoryView(directoryFixture).providers
const kenyaEscrow = providers.find((p) => p.id === 'kenyaescrow')!

function orderFixture(over: Partial<Order> = {}): Order {
  return {
    id: 'o1',
    reference: 'BK-7K3F9QX2',
    role: 'seller',
    status: 'submitted',
    status_label: 'New order request',
    open: true,
    store: { id: 's1', name: 'Clanix', slug: 'clanix', url: null },
    currency: 'KES',
    items: [
      {
        id: 'i1',
        listing_id: 'l1',
        name: 'Samsung A15',
        price_unit: null,
        image: null,
        requested_quantity: 2,
        requested_unit_price_minor: 1_500_000,
        requested_line_total_minor: 3_000_000,
        proposed_quantity: null,
        proposed_unit_price_minor: null,
        final_quantity: null,
        final_unit_price_minor: null,
        quantity: 2,
        unit_price_minor: 1_500_000,
        line_total_minor: 3_000_000,
        changed: false,
        removed: false,
      },
    ],
    totals: {
      requested_subtotal_minor: 3_000_000,
      seller_subtotal_minor: null,
      delivery_fee_minor: null,
      total_minor: null,
      display_total_minor: 3_000_000,
      final: false,
    },
    fulfilment: {
      method: 'delivery',
      requested_method: 'delivery',
      address: 'Kilimani, opposite Yaya Centre',
      contact_phone: '+254712345678',
      note: null,
      dispatch_note: null,
    },
    buyer_note: null,
    seller_note: null,
    decline_reason: null,
    cancel_reason: null,
    cancelled_by: null,
    problem: null,
    revision: 1,
    expires_at: null,
    expires_in_seconds: null,
    expiry_stage: null,
    allowed_actions: ['accept', 'decline'],
    payment: {
      arrangement: 'independent_escrow',
      arrangement_label: 'Independent escrow',
      provider: { id: 'kenyaescrow', name: kenyaEscrow.name, url: kenyaEscrow.url, domain: kenyaEscrow.domain, independent: true, notice: '' },
      reports: [],
      summary: { label: 'Not paid yet', awaiting_external_confirmation: false, status_note: null, verified: false },
      can_choose: false,
      allowed_reports: [],
      notice: 'BROKA never holds money.',
    },
    events: [],
    created_at: '2026-12-24T06:00:00Z',
    updated_at: '2026-12-24T06:00:00Z',
    ...over,
  }
}

const msg = (over: Partial<ThreadMessage> = {}): ThreadMessage => ({
  id: 'm1',
  role: 'buyer',
  content: 'Hi Jane, asking if 2 x Samsung A15 is still available.',
  kind: 'order_request',
  created_at: '2026-12-24T06:00:00Z',
  store_order_id: 'o1',
  ...over,
})

describe('order request messages in thread helpers', () => {
  it('threadFrom keeps the summary text and order id for order_request only', () => {
    const out = threadFrom(
      [
        { id: 'm1', role: 'buyer', msg_type: 'order_request', content: 'Order summary here', store_order_id: 'o1', created_at: '2026-12-24T06:00:00Z' },
        { id: 'm2', role: 'buyer', msg_type: 'image', content: 'https://cdn/x.jpg', store_order_id: 'o1', created_at: '2026-12-24T06:01:00Z' },
      ],
      'buyer',
    )
    expect(out.messages[0]).toMatchObject({ kind: 'order_request', content: 'Order summary here', store_order_id: 'o1' })
    expect(out.messages[1]!.content).toBe('')
    expect(out.messages[1]).not.toHaveProperty('store_order_id')
  })

  it('mention leaves order_request alone and timelineOf gives each card its own turn', () => {
    expect(mention('order_request')).toBeNull()
    const days = timelineOf([
      msg({ id: 'm1', role: 'seller' }),
      msg({ id: 'm2', role: 'seller' }),
      msg({ id: 'm3', role: 'seller', kind: 'text', content: 'Can I bring it today?' }),
    ])
    expect(days).toHaveLength(1)
    expect(days[0]!.entries).toHaveLength(3)
  })

  it('cardsFrom accepts only card-shaped entries', () => {
    const good = orderFixture()
    expect(cardsFrom({ o1: good, o2: { id: 3 }, o3: null })).toEqual({ o1: good })
    expect(cardsFrom(undefined)).toEqual({})
  })
})

describe('OrderRequestCard', () => {
  it('seller Accept confirms immediately, with an optional delivery charge, and decline sends a reason code', async () => {
    const onAction = vi.fn().mockResolvedValue(undefined)
    const { rerender } = render(<OrderRequestCard card={orderFixture()} fallbackText="Summary" onAction={onAction} />)
    expect(screen.getByText(/Samsung A15/)).toBeTruthy()
    expect(screen.getByText(/Kilimani/)).toBeTruthy()

    fireEvent.click(screen.getByRole('button', { name: /^Accept/ }))
    await waitFor(() => expect(onAction).toHaveBeenCalledWith('accept', { confirm_immediately: true }))
    onAction.mockClear()

    fireEvent.click(screen.getByLabelText(/Add a delivery fee/))
    fireEvent.change(screen.getByLabelText(/Delivery fee/), { target: { value: '250' } })
    fireEvent.click(screen.getByRole('button', { name: /^Accept/ }))
    await waitFor(() =>
      expect(onAction).toHaveBeenCalledWith('accept', { confirm_immediately: true, delivery_fee_minor: 25_000 }),
    )

    fireEvent.click(screen.getByRole('button', { name: 'Decline' }))
    fireEvent.click(screen.getByRole('button', { name: /Out of stock/ }))
    await waitFor(() =>
      expect(onAction).toHaveBeenCalledWith('decline', expect.objectContaining({ reason_code: 'out_of_stock' })),
    )

    // Once accepted: one clear next step.
    rerender(
      <OrderRequestCard
        card={orderFixture({ status: 'confirmed', allowed_actions: ['start_preparing', 'cancel'] })}
        fallbackText="Summary"
        onAction={onAction}
      />,
    )
    expect(screen.getByRole('button', { name: 'Start preparing' })).toBeTruthy()
  })

  it('buyer sees waiting state before accept, then Pay on the official provider domain after accept', async () => {
    const onAction = vi.fn().mockResolvedValue(undefined)
    const buyerOrder = orderFixture({
      role: 'buyer',
      allowed_actions: ['cancel'],
      payment: { ...orderFixture().payment, can_choose: true },
    })
    const { rerender } = render(<OrderRequestCard card={buyerOrder} fallbackText="Summary" onAction={onAction} />)
    expect(screen.queryByRole('link', { name: /Pay with/ })).toBeNull()

    rerender(<OrderRequestCard card={buyerOrder} fallbackText="Summary" onAction={onAction} />)
    const confirmed = orderFixture({
      role: 'buyer',
      status: 'confirmed',
      status_label: 'Confirmed - the store is next',
      allowed_actions: [],
      expires_at: new Date(Date.now() + 50 * 60_000).toISOString(),
      expiry_stage: 'buyer_payment',
      payment: {
        ...orderFixture().payment,
        can_choose: false,
        allowed_reports: ['buyer_reported_escrow_initiated'],
      },
    })
    rerender(<OrderRequestCard card={confirmed} fallbackText="Summary" onAction={onAction} providers={providers} />)
    const pay = screen.getByRole('link', { name: new RegExp(`Pay with`) }) as HTMLAnchorElement
    expect(pay.href).toBe(kenyaEscrow.url)
    expect(pay.target).toBe('_blank')
    expect(pay.rel).toContain('noopener')
    expect(screen.getAllByText(new RegExp(kenyaEscrow.domain)).length).toBeGreaterThan(0)
    expect(screen.getByText(/Stock held/i)).toBeTruthy()

    fireEvent.click(screen.getByRole('button', { name: /started escrow/i }))
    await waitFor(() =>
      expect(onAction).toHaveBeenCalledWith('payment-reports', { kind: 'buyer_reported_escrow_initiated' }),
    )
  })

  it('shows a readable error inside the card when an action fails, and keeps buttons usable', async () => {
    const onAction = vi.fn().mockRejectedValue(new Error('Only 1 left now.'))
    render(<OrderRequestCard card={orderFixture()} fallbackText="Summary" onAction={onAction} />)
    fireEvent.click(screen.getByRole('button', { name: /^Accept/ }))
    expect((await screen.findByRole('alert')).textContent).toContain('Only 1 left now.')
    expect((screen.getByRole('button', { name: /^Accept/ }) as HTMLButtonElement).disabled).toBe(false)
  })
})

describe('EnquiryThread with an order request card', () => {
  beforeEach(() => resetSession())

  it('renders the card instead of a plain bubble, hides duplicate steps for it, and posts seller actions to the seller route', async () => {
    const card = orderFixture({ status: 'confirmed', allowed_actions: ['start_preparing'] })
    const updated = orderFixture({ status: 'preparing', status_label: 'Being prepared', allowed_actions: ['dispatch'] })
    const stub = stubFetch({
      '/api/stores/session': json(SIGNED_IN),
      '/api/stores/seller/conversations/thread': json({
        messages: [
          { id: 'm1', role: 'buyer', content: 'Order summary', kind: 'order_request', store_order_id: 'o1', created_at: '2026-12-24T06:00:00Z' },
          { id: 'm2', role: 'buyer', content: 'Is it still available?', kind: 'text', created_at: '2026-12-24T06:01:00Z' },
        ],
        steps: [{ id: 's1', order_id: 'o1', reference: 'BK-7K3F9QX2', kind: 'submitted', label: 'Order sent', created_at: '2026-12-24T06:00:00Z' }],
        cards: { o1: card },
      }),
      '/api/stores/orders/o1/start-preparing': json(updated),
      '/api/stores/orders/o1/preparing': json(updated),
      '/api/stores/seller/orders/o1/preparing': json(updated),
      '/api/stores/seller/conversations/read': json({ ok: true }),
    })
    render(<EnquiryThread storeId="s1" storeName="Clanix" asStore={{ buyerId: 'u2', buyerName: 'Amina' }} focusOrderId="o1" />)
    const btn = await screen.findByRole('button', { name: 'Start preparing' })
    expect(screen.queryAllByTestId('order-step')).toHaveLength(0)
    fireEvent.click(btn)
    await waitFor(() => expect(screen.getByRole('button', { name: 'Mark dispatched' })).toBeTruthy())
    const posts = stub.to('/api/stores/seller/orders/o1/preparing', 'POST')
    expect(posts).toHaveLength(1)
    expect(stub.to('/api/stores/orders/o1/start-preparing', 'POST')).toHaveLength(0)
  })
})
