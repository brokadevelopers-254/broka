import { fireEvent, render, screen, waitFor } from '@testing-library/react'
import { beforeEach, describe, expect, it, vi } from 'vitest'

import { directoryView } from '@/lib/escrow-providers'
import { mention, timelineOf, type ThreadMessage } from '@/lib/messages'
import type { Order, PaymentDeadline } from '@/lib/orders'
import { resetSession } from '@/lib/session-client'
import { cardsFrom, threadFrom } from '@/lib/thread-shape'
import directoryFixture from '@/test/escrow-directory.json'
import deadlineContractJson from '@/test/payment-deadline-contract.json'

const deadlineContract = deadlineContractJson as unknown as Record<keyof typeof deadlineContractJson, PaymentDeadline>
import { json, SIGNED_IN, stubFetch } from '@/test/fixtures'

import { EnquiryThread } from './EnquiryThread'
import { OrderRequestCard, resetOrderCardProvidersCache } from './OrderRequestCard'

vi.mock('next/navigation', () => ({ useRouter: () => ({ push: vi.fn(), replace: vi.fn() }) }))

const providers = directoryView(directoryFixture).providers
const kenyaEscrow = providers.find((p) => p.id === 'kenyaescrow')!

function deadlineFixture(over: Partial<PaymentDeadline> = {}): PaymentDeadline {
  return {
    state: 'counting_down',
    label: 'Escrow payment window open',
    deadline_at: '2026-12-25T06:00:00Z',
    deadline_passed_at: null,
    resolution_until: null,
    active_target_at: '2026-12-25T06:00:00Z',
    seconds_remaining: 86340,
    remaining_text: '23h 59m left',
    in_resolution: false,
    external_confirmation_pending: false,
    escrow_initiated_reported_at: null,
    extension_count: 0,
    max_extensions: 2,
    extensions_remaining: 2,
    extension_minutes: 1440,
    extension_duration_label: '24 hours',
    initial_window_minutes: 1440,
    resolution_minutes: 1440,
    resolution_duration_label: '24 hours',
    initial_window_label: '24 hours',
    extension_requested_at: null,
    ...over,
  }
}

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
      expires_at: null,
      expiry_stage: null,
      payment: {
        ...orderFixture().payment,
        can_choose: false,
        allowed_reports: ['buyer_reported_escrow_initiated'],
        deadline: deadlineFixture(),
      },
    })
    rerender(<OrderRequestCard card={confirmed} fallbackText="Summary" onAction={onAction} providers={providers} />)
    const pay = screen.getByRole('link', { name: new RegExp(`Pay with`) }) as HTMLAnchorElement
    expect(pay.href).toBe(kenyaEscrow.url)
    expect(pay.target).toBe('_blank')
    expect(pay.rel).toContain('noopener')
    expect(screen.getAllByText(new RegExp(kenyaEscrow.domain)).length).toBeGreaterThan(0)
    expect(screen.getByTestId('order-payment-deadline').textContent).toContain('Escrow payment window open')
    expect(screen.getByTestId('order-payment-deadline').textContent).toContain('23h 59m left')
    expect(screen.queryByText(/Stock held/i)).toBeNull()

    fireEvent.click(screen.getByRole('button', { name: /started escrow/i }))
    await waitFor(() =>
      expect(onAction).toHaveBeenCalledWith('payment-reports', { kind: 'buyer_reported_escrow_initiated' }),
    )
  })

  it('renders deadline-passed grace, external-pending and direct states from payment.deadline only', async () => {
    const onAction = vi.fn().mockResolvedValue(undefined)
    const sellerGrace = orderFixture({
      role: 'seller',
      status: 'confirmed',
      allowed_actions: ['approve_payment_extension', 'start_preparing'],
      payment: {
        ...orderFixture().payment,
        deadline: deadlineFixture({
          state: 'deadline_passed',
          in_resolution: true,
          label: 'Payment window passed - grace period active',
          remaining_text: '23h 30m left',
          resolution_until: '2026-12-25T12:00:00Z',
          extension_count: 1,
          extensions_remaining: 1,
        }),
      },
    })
    const { rerender } = render(<OrderRequestCard card={sellerGrace} fallbackText="Summary" onAction={onAction} providers={providers} />)
    expect(screen.getByTestId('order-deadline-passed').textContent).toContain('Payment window passed - grace period active')
    expect(screen.getByTestId('order-deadline-passed').textContent).toContain('Stock is still reserved during the grace period')
    expect(screen.getByTestId('order-extension-count').textContent).toBe('Extensions used: 1 of 2')
    expect(screen.queryByTestId('order-payment-deadline')).toBeNull()

    fireEvent.click(screen.getByTestId('order-extend-payment'))
    await waitFor(() => expect(onAction).toHaveBeenCalledWith('approve_payment_extension', {}))

    // Buyer reported escrow initiation: clear external-pending banner, NO countdown anywhere.
    const external = orderFixture({
      role: 'buyer',
      status: 'confirmed',
      allowed_actions: [],
      payment: {
        ...orderFixture().payment,
        summary: { label: 'Escrow reported', awaiting_external_confirmation: true, status_note: null, verified: false },
        deadline: deadlineFixture({
          state: 'external_payment_pending',
          label: 'Escrow initiation reported - awaiting external confirmation',
          remaining_text: null,
          seconds_remaining: null,
          deadline_at: null,
          active_target_at: null,
          external_confirmation_pending: true,
        }),
      },
    })
    rerender(<OrderRequestCard card={external} fallbackText="Summary" onAction={onAction} providers={providers} />)
    expect(screen.getByTestId('order-external-payment-pending').textContent).toContain('not verified by BROKA')
    expect(screen.queryByTestId('order-payment-deadline')).toBeNull()
    expect(screen.queryByTestId('order-deadline-passed')).toBeNull()
    expect(screen.getByTestId('order-request-card').textContent).not.toMatch(/min left/)
    expect(screen.queryByTestId('order-request-extension')).toBeNull()

    // Direct payment: never an escrow countdown.
    const direct = orderFixture({
      role: 'buyer',
      status: 'confirmed',
      payment: {
        ...orderFixture().payment,
        arrangement: 'direct_to_seller',
        provider: null,
        deadline: deadlineFixture({ state: 'not_applicable', label: 'Direct payment - no escrow timer', remaining_text: null }),
      },
    })
    rerender(<OrderRequestCard card={direct} fallbackText="Summary" onAction={onAction} providers={providers} />)
    expect(screen.queryByTestId('order-payment-deadline')).toBeNull()
    expect(screen.queryByTestId('order-deadline-passed')).toBeNull()
    expect(screen.getByTestId('order-request-card').textContent).not.toMatch(/Stock held/)
  })

  it('lets a buyer request more time and shows the request on the seller card', async () => {
    const onAction = vi.fn().mockResolvedValue(undefined)
    const buyerReq = orderFixture({
      role: 'buyer',
      status: 'confirmed',
      allowed_actions: ['request_payment_extension'],
      payment: { ...orderFixture().payment, deadline: deadlineFixture() },
    })
    const { rerender } = render(<OrderRequestCard card={buyerReq} fallbackText="Summary" onAction={onAction} providers={providers} />)
    fireEvent.click(screen.getByTestId('order-request-extension'))
    await waitFor(() => expect(onAction).toHaveBeenCalledWith('request_payment_extension', {}))

    const sellerView = orderFixture({
      role: 'seller',
      status: 'confirmed',
      allowed_actions: ['approve_payment_extension'],
      payment: {
        ...orderFixture().payment,
        deadline: deadlineFixture({ extension_requested_at: '2026-12-24T08:00:00Z' }),
      },
    })
    rerender(<OrderRequestCard card={sellerView} fallbackText="Summary" onAction={onAction} providers={providers} />)
    expect(screen.getByTestId('order-extension-requested').textContent).toContain('Buyer requested more payment time')
    expect(screen.getByTestId('order-extend-payment').textContent).toContain('Extend by 24 hours')
  })

  it('syncs async card arrival and backend arrangement updates without flashing escrow for direct orders', () => {
    const onAction = vi.fn().mockResolvedValue(undefined)
    const { rerender } = render(<OrderRequestCard card={undefined} fallbackText="Summary" onAction={onAction} providers={providers} />)
    expect(screen.queryByLabelText('Payment method')).toBeNull()

    const directBuyer = orderFixture({
      role: 'buyer',
      status: 'confirmed',
      payment: {
        ...orderFixture().payment,
        arrangement: 'direct_to_seller',
        provider: null,
        can_choose: true,
        deadline: deadlineFixture({ state: 'not_applicable', remaining_text: null }),
      },
    })
    rerender(<OrderRequestCard card={directBuyer} fallbackText="Summary" onAction={onAction} providers={providers} />)
    const sel = screen.getByLabelText('Payment method') as HTMLSelectElement
    expect(sel.value).toBe('direct_to_seller')

    // Buyer edits local pick: shown without sending until Save is clicked.
    fireEvent.change(sel, { target: { value: 'independent_escrow' } })
    expect((screen.getByLabelText('Payment method') as HTMLSelectElement).value).toBe('independent_escrow')

    // Backend later reports a different saved arrangement/provider: card syncs to saved truth.
    const other = providers[1]!
    const updated = orderFixture({
      role: 'buyer',
      status: 'confirmed',
      payment: {
        ...orderFixture().payment,
        arrangement: 'independent_escrow',
        provider: { id: other.id, name: other.name, url: other.url, domain: other.domain, independent: true, notice: '' },
        can_choose: true,
        deadline: deadlineFixture(),
      },
    })
    rerender(<OrderRequestCard card={updated} fallbackText="Summary" onAction={onAction} providers={providers} />)
    expect((screen.getByLabelText('Payment method') as HTMLSelectElement).value).toBe('independent_escrow')
    expect((screen.getByLabelText('Escrow provider') as HTMLSelectElement).value).toBe(other.id)
  })

  it('disables escrow and never posts it without a provider when directory is empty or fetch fails', async () => {
    const onAction = vi.fn().mockResolvedValue(undefined)
    const unchosen = orderFixture({
      role: 'buyer',
      status: 'confirmed',
      payment: {
        ...orderFixture().payment,
        arrangement: null,
        provider: null,
        can_choose: true,
        deadline: deadlineFixture({ state: 'not_started', remaining_text: null }),
      },
    })
    const { rerender } = render(<OrderRequestCard card={unchosen} fallbackText="Summary" onAction={onAction} providers={[]} />)
    const sel = screen.getByLabelText('Payment method') as HTMLSelectElement
    expect(sel.value).toBe('direct_to_seller')
    expect(screen.getByTestId('order-escrow-unavailable').textContent).toContain('temporarily unavailable')
    const escrowOption = screen.getByRole('option', { name: /Escrow/ }) as HTMLOptionElement
    expect(escrowOption.disabled).toBe(true)

    // Even if a script forces the disabled value, Save can never send escrow without a provider.
    fireEvent.change(sel, { target: { value: 'independent_escrow' } })
    const saveBtn = screen.queryByRole('button', { name: 'Save payment choice' }) as HTMLButtonElement | null
    if (saveBtn && !saveBtn.disabled) fireEvent.click(saveBtn)
    const escrowCalls = onAction.mock.calls.filter(
      (c) => c[0] === 'payment-arrangement' && (c[1] as Record<string, unknown>)?.arrangement === 'independent_escrow',
    )
    expect(escrowCalls).toEqual([])

    // Fetch-failure path (no givenProviders): explicit error status, not silent empty list, and retryable cache.
    resetOrderCardProvidersCache()
    stubFetch({ '/api/stores/escrow-providers': json({ error: 'down' }, 503) })
    const canChooseBuyer = { ...unchosen, payment: { ...unchosen.payment, arrangement: 'direct_to_seller' as const } }
    rerender(<OrderRequestCard card={canChooseBuyer} fallbackText="Summary" onAction={onAction} providers={undefined} />)
    await waitFor(() => expect(screen.getByTestId('order-escrow-unavailable').textContent).toContain('could not be loaded'))
    expect((screen.getByLabelText('Payment method') as HTMLSelectElement).value).toBe('direct_to_seller')
    resetOrderCardProvidersCache()
  })

  it('renders the shared web/Flutter backend contract labels and remaining_text verbatim', () => {
    const onAction = vi.fn().mockResolvedValue(undefined)
    const cd = orderFixture({
      role: 'buyer',
      status: 'confirmed',
      payment: { ...orderFixture().payment, deadline: deadlineContract.counting_down },
    })
    const { rerender } = render(<OrderRequestCard card={cd} fallbackText="Summary" onAction={onAction} providers={providers} />)
    expect(screen.getByTestId('order-payment-deadline').textContent).toContain(deadlineContract.counting_down.label)
    expect(screen.getByTestId('order-payment-deadline').textContent).toContain(deadlineContract.counting_down.remaining_text)

    rerender(
      <OrderRequestCard
        card={{ ...cd, payment: { ...cd.payment, deadline: deadlineContract.deadline_passed } }}
        fallbackText="Summary"
        onAction={onAction}
        providers={providers}
      />,
    )
    expect(screen.getByTestId('order-deadline-passed').textContent).toContain(deadlineContract.deadline_passed.label)
    expect(screen.getByTestId('order-deadline-passed').textContent).toContain(deadlineContract.deadline_passed.remaining_text!)

    rerender(
      <OrderRequestCard
        card={{ ...cd, payment: { ...cd.payment, deadline: deadlineContract.external_payment_pending } }}
        fallbackText="Summary"
        onAction={onAction}
        providers={providers}
      />,
    )
    expect(screen.getByTestId('order-external-payment-pending')).toBeTruthy()
    expect(screen.queryByTestId('order-payment-deadline')).toBeNull()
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
