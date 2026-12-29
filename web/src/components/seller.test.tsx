import { fireEvent, render, screen, waitFor, within } from '@testing-library/react'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'

import type { NotificationSummary } from '@/lib/notifications'
import type { Order, OrderSummary } from '@/lib/orders'
import type { StoreThreads } from '@/lib/seller'
import { resetSession } from '@/lib/session-client'
import { type Call, json, order, SIGNED_IN, stubFetch } from '@/test/fixtures'

import { EnquiryThread } from './EnquiryThread'
import { SellerHome } from './SellerHome'
import { SellerMessages } from './SellerMessages'
import { SellerOrderView } from './SellerOrderView'

const router = vi.hoisted(() => ({ replace: vi.fn(), push: vi.fn() }))
vi.mock('next/navigation', () => ({ useRouter: () => router }))

let visibility: DocumentVisibilityState = 'visible'

beforeEach(() => {
  resetSession()
  router.replace.mockReset()
  visibility = 'visible'
  Object.defineProperty(document, 'visibilityState', { configurable: true, get: () => visibility })
  Element.prototype.scrollIntoView = vi.fn()
  // A computer: wide enough for the list beside the conversation.
  vi.stubGlobal('matchMedia', (query: string) => ({
    matches: query.includes('min-width') || query.includes('pointer: fine'),
    media: query,
    addEventListener: () => {},
    removeEventListener: () => {},
  }))
})

afterEach(() => {
  delete (document as { visibilityState?: unknown }).visibilityState
})

const summary = (over: Partial<NonNullable<NotificationSummary['seller']>> = {}): NotificationSummary => ({
  order_updates_unread: 0,
  conversations_unread: 0,
  seller: {
    store: { id: 's1', name: 'Clanix', slug: 'clanix' },
    orders_new: 2,
    orders_needs_action: 3,
    conversations_awaiting_reply: 1,
    conversations_unread: 1,
    ...over,
  },
})

const listed = (over: Partial<OrderSummary> = {}): OrderSummary => ({
  id: 'o1',
  reference: 'BK-1001',
  status: 'submitted',
  status_label: 'New order request',
  open: true,
  needs_action: true,
  item_count: 2,
  first_item: 'Samsung A15',
  currency: 'KES',
  total_minor: 3_000_000,
  final: false,
  fulfilment: 'delivery',
  created_at: '2026-11-18T05:00:00Z',
  updated_at: '2026-11-18T05:00:00Z',
  expires_at: '2026-11-19T05:00:00Z',
  store: { id: 's1', name: 'Clanix', slug: 'clanix' },
  buyer_name: 'Amina',
  ...over,
})

const threads: StoreThreads = {
  awaiting_reply: 1,
  unread: 1,
  items: [
    {
      key: 'store:s1:b1', store_id: 's1', listing_id: null, listing_name: null, buyer_id: 'b1', buyer_name: 'Amina',
      last: { role: 'buyer', text: 'Great, how much?', at: '2026-11-18T05:03:00Z' }, unread: 2, awaiting_reply: true,
    },
    {
      key: 'listing:l1:b2', store_id: 's1', listing_id: 'l1', listing_name: 'Samsung A15', buyer_id: 'b2', buyer_name: 'Baraka',
      last: { role: 'seller', text: 'Yes, two left.', at: '2026-11-18T04:00:00Z' }, unread: 0, awaiting_reply: false,
    },
  ],
}

describe("the store's front desk", () => {
  it("says what is waiting, lists the orders that need the store, and the customers waiting for a reply", async () => {
    const stub = stubFetch({
      '/api/stores/session': json(SIGNED_IN),
      '/api/stores/notifications/summary': json(summary()),
      '/api/stores/seller/orders': (c) =>
        json({ items: [listed()], total: 1, counts: { needs_action: 3, new: 2 }, group: new URL(c.url, 'https://x').searchParams.get('group') }),
      '/api/stores/seller/conversations': json(threads),
    })
    render(<SellerHome />)
    expect(await screen.findByRole('heading', { name: 'Clanix', level: 1 })).toBeTruthy()
    const stats = screen.getByTestId('store-stats')
    expect(within(stats).getByText('New orders').previousSibling!.textContent).toBe('2')
    expect(within(stats).getByText('Customers waiting for a reply').closest('a')!.getAttribute('href')).toBe('/store/seller/messages')

    const row = await screen.findByTestId('store-order')
    expect(row.getAttribute('href')).toBe('/store/seller/orders/o1')
    expect(row.textContent).toMatch(/Amina/)
    expect(row.textContent).toMatch(/Needs you/)
    expect(new URL(stub.to('/api/stores/seller/orders')[0]!.url, 'https://x').searchParams.get('group')).toBe('needs_action')

    // A number on the desk opens its list.
    fireEvent.click(within(stats).getByText('New orders'))
    await waitFor(() =>
      expect(stub.to('/api/stores/seller/orders').some((c) => new URL(c.url, 'https://x').searchParams.get('group') === 'new')).toBe(true),
    )

    const waiting = (await screen.findAllByTestId('store-thread'))[0]!
    expect(waiting.textContent).toMatch(/Waiting for your reply/)
    expect(waiting.getAttribute('href')).toBe('/store/seller/messages?store=s1&buyer=b1')
  })

  it("an account without a store is told so, and offered the app to open one", async () => {
    stubFetch({
      '/api/stores/session': json(SIGNED_IN),
      '/api/stores/notifications/summary': json({ order_updates_unread: 0, conversations_unread: 0, seller: null }),
    })
    render(<SellerHome />)
    expect(await screen.findByTestId('no-store')).toBeTruthy()
  })
})

/** An order to the store, as the API shows it to the store's owner. */
const toStore = (over: Partial<Order> = {}): Order =>
  order({
    role: 'seller',
    status: 'submitted',
    status_label: 'New order request',
    allowed_actions: ['accept', 'propose', 'decline'],
    buyer: { id: 'b1', name: 'Amina', phone_verified: true },
    seller_note: null,
    totals: { ...order().totals, seller_subtotal_minor: null, delivery_fee_minor: null, total_minor: null, display_total_minor: 3_000_000 },
    items: [{ ...order().items[0]!, proposed_quantity: null, proposed_unit_price_minor: null, quantity: 2, line_total_minor: 3_000_000, changed: false }],
    ...over,
  })

function openStoreOrder(current: Order, answers: Record<string, (c: Call) => Response> = {}) {
  const stub = stubFetch({
    '/api/stores/session': json(SIGNED_IN),
    '/api/stores/orders/o1': json(current),
    '/api/stores/seller/conversations': json(threads),
    ...Object.fromEntries(Object.entries(answers).map(([action, fn]) => [`/api/stores/seller/orders/o1/${action}`, fn])),
  })
  render(<SellerOrderView orderId="o1" />)
  return stub
}

const button = (name: string | RegExp) => screen.getByRole('button', { name }) as HTMLButtonElement

describe('a store answering an order on the website', () => {
  it('accepts with a delivery charge typed in shillings, sent in cents', async () => {
    const accepted = toStore({ status: 'awaiting_buyer_confirmation', status_label: 'Waiting for the buyer to confirm', allowed_actions: ['propose', 'decline'] })
    const stub = openStoreOrder(toStore(), { accept: () => json(accepted) })
    fireEvent.click(await screen.findByRole('button', { name: 'Accept the order' }))
    const fee = screen.getByLabelText(/Delivery charge in KES/)
    fireEvent.change(fee, { target: { value: 'two hundred' } })
    expect(button('Accept the order').disabled).toBe(true)
    fireEvent.change(fee, { target: { value: '250' } })
    fireEvent.click(button('Accept the order'))
    expect((await screen.findByTestId('seller-done')).textContent).toMatch(/Amina is asked to confirm/)
    expect(stub.to('/api/stores/seller/orders/o1/accept', 'POST')[0]!.body).toEqual({ delivery_fee_minor: 25_000 })
    expect(stub.to('/api/stores/seller/orders/o1/accept', 'POST')[0]!.headers['x-broka-web']).toBe('1')
  })

  it('declining needs a reason the buyer will see', async () => {
    const stub = openStoreOrder(toStore(), {
      decline: () => json(toStore({ status: 'declined', status_label: 'Declined', open: false, allowed_actions: [], decline_reason: 'Out of stock' })),
    })
    fireEvent.click(await screen.findByRole('button', { name: 'Decline' }))
    expect(button('Yes, decline the order').disabled).toBe(true)
    fireEvent.change(screen.getByLabelText(/Why\? Amina sees this/), { target: { value: 'Out of stock' } })
    fireEvent.click(button('Yes, decline the order'))
    expect(await screen.findByText('You declined it: Out of stock')).toBeTruthy()
    expect(stub.to('/api/stores/seller/orders/o1/decline', 'POST')[0]!.body).toEqual({ reason: 'Out of stock' })
  })

  it('proposes changes line by line, and only a proposal that keeps something in the order', async () => {
    const stub = openStoreOrder(toStore(), { propose: () => json(toStore({ status: 'seller_proposed_changes', allowed_actions: ['propose', 'decline'] })) })
    fireEvent.click(await screen.findByRole('button', { name: 'Propose changes' }))
    const line = screen.getByTestId('proposal-line')
    const [quantity, price] = within(line).getAllByRole('textbox') as HTMLInputElement[]
    fireEvent.change(quantity!, { target: { value: '0' } })
    expect(button('Send the changes').disabled).toBe(true)
    fireEvent.change(quantity!, { target: { value: '1' } })
    fireEvent.change(price!, { target: { value: '14,500' } })
    fireEvent.click(button('Send the changes'))
    await waitFor(() => expect(stub.to('/api/stores/seller/orders/o1/propose', 'POST')).toHaveLength(1))
    expect(stub.to('/api/stores/seller/orders/o1/propose', 'POST')[0]!.body).toEqual({
      items: [{ item_id: 'i1', quantity: 1, unit_price_minor: 1_450_000 }],
      fulfilment: 'delivery',
    })
  })

  it('reporting delivered says only the buyer completes the order, and sends only the report', async () => {
    const dispatched = toStore({ status: 'dispatched', status_label: 'On its way', allowed_actions: ['mark_delivered', 'cancel'] })
    const stub = openStoreOrder(dispatched, {
      delivered: () => json(toStore({ status: 'delivered', status_label: 'Reported delivered', allowed_actions: [] })),
    })
    fireEvent.click(await screen.findByRole('button', { name: 'Report delivered' }))
    expect(screen.getByRole('group', { name: 'Report delivered' }).textContent).toMatch(/only they can complete the order/)
    fireEvent.click(button('Yes, I handed it over'))
    expect(await screen.findByText(/Amina completes the order by confirming they have it/)).toBeTruthy()
    expect(stub.to('/api/stores/seller/orders/o1/delivered', 'POST')[0]!.body).toEqual({})
    expect(stub.to('/api/stores/orders/o1/received')).toHaveLength(0)
  })

  it("offers only what the order allows the store now, and links the order to the conversation with its buyer", async () => {
    openStoreOrder(toStore({ status: 'confirmed', status_label: 'Confirmed - ready to prepare', allowed_actions: ['start_preparing', 'dispatch', 'cancel'] }))
    expect(await screen.findByRole('button', { name: 'Start preparing' })).toBeTruthy()
    expect(screen.queryByRole('button', { name: 'Accept the order' })).toBeNull()
    expect(screen.queryByRole('button', { name: 'Report delivered' })).toBeNull()
    const link = await screen.findByRole('link', { name: /Message Amina.* · waiting for your reply/ })
    expect(link.getAttribute('href')).toBe('/store/seller/messages?store=s1&buyer=b1')
  })

  it('offers to message the buyer from the order even before they have written', async () => {
    const stub = stubFetch({
      '/api/stores/session': json(SIGNED_IN),
      '/api/stores/orders/o1': json(toStore({ status: 'submitted', allowed_actions: ['accept', 'propose', 'decline'] })),
      '/api/stores/seller/conversations': json({ items: [], awaiting_reply: 0, unread: 0 }),
    })
    render(<SellerOrderView orderId="o1" />)
    const link = await screen.findByRole('link', { name: /^Message Amina/ })
    expect(link.getAttribute('href')).toBe('/store/seller/messages?store=s1&buyer=b1')
    expect(within(screen.getByTestId('order-conversation')).getAllByRole('link')).toHaveLength(1)
    expect(stub.to('/api/stores/seller/conversations')).toHaveLength(1)
  })

  it("an order the account placed opens on the buyer's page instead", async () => {
    openStoreOrder(order())
    await waitFor(() => expect(router.replace).toHaveBeenCalledWith('/store/orders/o1'))
  })

  it("sends the deal, not the buyer's details, when Zeno guides the store through escrow", async () => {
    const escrowPaid = toStore({
      payment: {
        ...order().payment,
        arrangement: 'independent_escrow',
        arrangement_label: 'Paid through escrow',
        provider: {
          id: 'kenyaescrow',
          name: 'Kenya Escrow',
          url: 'https://kenyaescrow.com/',
          domain: 'kenyaescrow.com',
          independent: true,
          notice: 'BROKA does not hold the money.',
        },
      },
    })
    const stub = stubFetch({
      '/api/stores/session': json(SIGNED_IN),
      '/api/stores/orders/o1': json(escrowPaid),
      '/api/stores/seller/conversations': json(threads),
      '/api/stores/zeno/assistant': json({
        reply: 'Step 1 of 7 · Selling with Kenya Escrow\n\nAgree on the item and price first.',
        suggestions: [],
      }),
    })
    render(<SellerOrderView orderId="o1" />)
    const guideButton = await screen.findByRole('button', { name: 'Zeno, show me how to get paid through Kenya Escrow' })
    fireEvent.click(guideButton)
    const open = screen.queryByRole('button', { name: 'Let Zeno guide me, step by step' })
    if (open) fireEvent.click(open)
    await waitFor(() => expect(stub.to('/api/stores/zeno/assistant')).toHaveLength(1))
    const body = stub.to('/api/stores/zeno/assistant')[0]!.body as {
      guide_context?: { provider_id?: string; visual_guide?: boolean; deal?: Record<string, unknown> }
    }
    expect(body.guide_context?.provider_id).toBe('kenya_escrow')
    expect(body.guide_context?.visual_guide).toBe(true)
    expect(body.guide_context?.deal).toEqual({
      item_description: '2 x Samsung A15',
      currency: 'KES',
      role: 'seller',
      agreed_amount: 30_000,
    })
    // The buyer's name, phone and delivery address never leave the page.
    const sent = JSON.stringify(body)
    expect(sent).not.toContain('Amina')
    expect(sent).not.toContain('+254712345678')
    expect(sent).not.toContain('Kilimani')
  })
})

const thread = [
  { id: 'm1', role: 'buyer', content: 'Is it in stock?', kind: 'text', created_at: '2026-11-18T05:00:00Z' },
  { id: 'm2', role: 'seller', content: 'Yes, two left.', kind: 'text', created_at: '2026-11-18T05:01:00Z' },
  { id: 'm3', role: 'buyer', content: 'Great, how much?', kind: 'text', created_at: '2026-11-18T05:03:00Z' },
]

describe('a store answering its customers on the website', () => {
  function openConversation() {
    return stubFetch({
      '/api/stores/session': json(SIGNED_IN),
      '/api/stores/notifications/summary': json(summary()),
      '/api/stores/seller/conversations': json(threads),
      '/api/stores/seller/conversations/thread': json({ messages: thread }),
      '/api/stores/seller/conversations/read': json({ read: true }),
      '/api/stores/seller/conversations/reply': json({ ok: true, message: { id: 'm4' } }),
    })
  }

  it("shows the customer's messages as theirs and the store's as its own, and reads them on screen up to the newest", async () => {
    const stub = openConversation()
    render(<SellerMessages store="s1" buyer="b1" />)
    const theirs = (await screen.findByText('Great, how much?', { selector: 'p' })).closest('li')!
    const mine = screen.getByText('Yes, two left.', { selector: 'p' }).closest('li')!
    expect(theirs.className).toMatch(/theirs/)
    expect(mine.className).toMatch(/mine/)
    expect(new URL(stub.to('/api/stores/seller/conversations/thread')[0]!.url, 'https://x').search).toBe('?store=s1&buyer=b1')
    await waitFor(() => expect(stub.to('/api/stores/seller/conversations/read', 'POST')).toHaveLength(1))
    expect(stub.to('/api/stores/seller/conversations/read', 'POST')[0]!.body).toEqual({ store: 's1', buyer: 'b1', up_to_message_id: 'm3' })
  })

  it("replies as the store's owner, with the id that makes a retry the same message", async () => {
    const stub = openConversation()
    render(<SellerMessages store="s1" buyer="b1" />)
    const input = (await screen.findByLabelText('Your message')) as HTMLTextAreaElement
    fireEvent.change(input, { target: { value: 'KES 15,000, delivered.' } })
    fireEvent.click(screen.getByRole('button', { name: 'Send' }))
    await waitFor(() => expect(stub.to('/api/stores/seller/conversations/reply', 'POST')).toHaveLength(1))
    const body = stub.to('/api/stores/seller/conversations/reply', 'POST')[0]!.body as Record<string, unknown>
    expect(body).toMatchObject({ store: 's1', buyer: 'b1', content: 'KES 15,000, delivered.', me: 'u1' })
    expect(body.client_msg_id).toMatch(/^[A-Za-z0-9_-]{8,64}$/)
  })

  it('lists the customers waiting for a reply first, beside the open conversation', async () => {
    openConversation()
    render(<SellerMessages store="s1" buyer="b1" />)
    const rows = await screen.findAllByTestId('store-thread')
    expect(rows[0]!.getAttribute('aria-current')).toBe('true')
    expect(rows[0]!.textContent).toMatch(/Waiting for your reply/)
    expect(rows[1]!.textContent).toMatch(/You: Yes, two left\./)
  })
})

describe("the buyer's conversation with a store", () => {
  it("is marked read up to the store's newest message on screen - not up to now, and not while the tab is hidden", async () => {
    visibility = 'hidden'
    const stub = stubFetch({
      '/api/stores/session': json(SIGNED_IN),
      '/api/stores/s1/enquiries/read': json({ read: true }),
      '/api/stores/s1/enquiries': json({ messages: [thread[1], { ...thread[0], id: 'm0' }, { ...thread[1], id: 'm5', content: 'Delivery is free.' }] }),
    })
    render(<EnquiryThread storeId="s1" storeName="Clanix" />)
    await screen.findByText('Delivery is free.')
    await new Promise((r) => setTimeout(r, 20))
    expect(stub.to('/api/stores/s1/enquiries/read')).toHaveLength(0)

    visibility = 'visible'
    document.dispatchEvent(new Event('visibilitychange'))
    await waitFor(() => expect(stub.to('/api/stores/s1/enquiries/read', 'POST')).toHaveLength(1))
    expect(stub.to('/api/stores/s1/enquiries/read', 'POST')[0]!.body).toEqual({ up_to_message_id: 'm5' })
  })
})
