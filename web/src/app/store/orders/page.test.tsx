import { render, screen, waitFor, within } from '@testing-library/react'
import { beforeEach, describe, expect, it, vi } from 'vitest'

import { resetSession } from '@/lib/session-client'
import { json, order, SIGNED_IN, stubFetch } from '@/test/fixtures'

const api = vi.hoisted(() => ({
  getEscrowDirectory: vi.fn().mockResolvedValue({ providers: [], disclaimer: '', notices: [] }),
}))
vi.mock('@/lib/api', () => api)
const router = vi.hoisted(() => ({ replace: vi.fn(), push: vi.fn() }))
vi.mock('next/navigation', () => ({ useRouter: () => router }))

const { default: OrdersPage } = await import('./page')
const { default: OrderPage } = await import('./[orderId]/page')
const { default: AccountMessagesPage } = await import('../account/messages/page')
const { default: NotificationsPage } = await import('../account/notifications/page')
const { default: SellerPage } = await import('../seller/page')
const { default: SellerMessagesPage } = await import('../seller/messages/page')
const { default: OrderLinkPage } = await import('../order/[reference]/page')

const SELLER_SUMMARY = {
  order_updates_unread: 4,
  conversations_unread: 1,
  seller: {
    store: { id: 's1', name: 'Clanix', slug: 'clanix' },
    orders_new: 1,
    orders_needs_action: 2,
    conversations_awaiting_reply: 1,
    conversations_unread: 1,
  },
}

beforeEach(() => resetSession())

const accountTabs = () => screen.getByRole('navigation', { name: 'Your account' })

describe("the buyer's account pages", () => {
  it("the orders, from every store, are under BROKA's account header - never one store's", async () => {
    stubFetch({
      '/api/stores/session': json(SIGNED_IN),
      '/api/stores/orders?scope=open': json({ items: [], total: 0 }),
    })
    render(<OrdersPage />)
    expect(within(accountTabs()).getByRole('link', { name: 'Orders' }).getAttribute('aria-current')).toBe('page')
    expect(screen.queryByRole('navigation', { name: 'Store sections' })).toBeNull()
    expect(screen.getByRole('main').id).toBe('main-content')
    expect(await screen.findByRole('heading', { name: 'Your orders' })).toBeTruthy()
  })

  it('one order sits inside Orders, and leads to its own store', async () => {
    stubFetch({
      '/api/stores/session': json(SIGNED_IN),
      '/api/stores/orders/o1': json(order()),
    })
    render(await OrderPage({ params: Promise.resolve({ orderId: 'o1' }) }))
    expect(within(accountTabs()).getByRole('link', { name: 'Orders' }).getAttribute('aria-current')).toBe('true')
    expect(within(await screen.findByTestId('order-store')).getByRole('link', { name: /Visit the store/ }).getAttribute('href')).toBe(
      '/store/clanix',
    )
  })

  it('the messages from every store are the account\'s Messages', async () => {
    stubFetch({
      '/api/stores/session': json(SIGNED_IN),
      '/api/stores/conversations': json({ conversations: [], partial: false }),
    })
    render(<AccountMessagesPage />)
    expect(within(accountTabs()).getByRole('link', { name: 'Messages' }).getAttribute('aria-current')).toBe('page')
    expect(await screen.findByRole('heading', { name: 'Messages', level: 1 })).toBeTruthy()
  })

  it("the tabs say what is waiting - and only a store's owner has a My store tab", async () => {
    stubFetch({
      '/api/stores/session': json(SIGNED_IN),
      '/api/stores/notifications/summary': json(SELLER_SUMMARY),
      '/api/stores/notifications/feed': json({ items: [], unread: 0 }),
      '/api/stores/notifications/preferences': json({}, 500),
    })
    render(<NotificationsPage />)
    const tabs = accountTabs()
    expect(within(tabs).getByRole('link', { name: /Updates/ }).getAttribute('aria-current')).toBe('page')
    expect(await within(tabs).findByLabelText('4 unread updates')).toBeTruthy()
    expect(within(tabs).getByLabelText('1 with new replies')).toBeTruthy()
    // New orders and customers waiting, together.
    expect(within(tabs).getByLabelText('3 waiting for you')).toBeTruthy()
    expect(within(tabs).getByRole('link', { name: /My store/ }).getAttribute('href')).toBe('/store/seller')
  })

  it("the store's page is under the account, its tab current", async () => {
    stubFetch({
      '/api/stores/session': json(SIGNED_IN),
      '/api/stores/notifications/summary': json(SELLER_SUMMARY),
      '/api/stores/seller/orders': json({ items: [], total: 0, counts: {} }),
      '/api/stores/seller/conversations': json({ items: [], awaiting_reply: 0, unread: 0 }),
    })
    render(<SellerPage />)
    expect(await screen.findByRole('heading', { name: 'Clanix', level: 1 })).toBeTruthy()
    expect(within(accountTabs()).getByRole('link', { name: /My store/ }).getAttribute('aria-current')).toBe('page')
  })

  it("a conversation's address is read for ids only: anything else opens the list, not a guess", async () => {
    const stub = stubFetch({
      '/api/stores/session': json(SIGNED_IN),
      '/api/stores/notifications/summary': json(SELLER_SUMMARY),
      '/api/stores/seller/conversations': json({ items: [], awaiting_reply: 0, unread: 0 }),
    })
    render(await SellerMessagesPage({ searchParams: Promise.resolve({ store: 's1', buyer: '../admin' }) }))
    expect(await screen.findByTestId('no-store-conversations')).toBeTruthy()
    expect(stub.to('/api/stores/seller/conversations/thread')).toHaveLength(0)
  })

  it("a text's order link asks the signed-out visitor to sign in first, and opens nothing", async () => {
    const stub = stubFetch({ '/api/stores/session': json({ signed_in: false }) })
    render(await OrderLinkPage({ params: Promise.resolve({ reference: 'BK-7K3F9QX2' }) }))
    expect(await screen.findByRole('heading', { name: 'Sign in to see this order' })).toBeTruthy()
    expect(stub.to('/api/stores/links/order')).toHaveLength(0)
  })

  it("a text's order link opens the signed-in account's own page for the order", async () => {
    stubFetch({
      '/api/stores/session': json(SIGNED_IN),
      '/api/stores/links/order/BK-7K3F9QX2': json({ role: 'seller', path: '/store/seller/orders/o1' }),
    })
    render(await OrderLinkPage({ params: Promise.resolve({ reference: 'BK-7K3F9QX2' }) }))
    await waitFor(() => expect(router.replace).toHaveBeenCalledWith('/store/seller/orders/o1'))
  })
})
