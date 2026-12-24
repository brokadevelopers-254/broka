import { act, fireEvent, render, screen, waitFor } from '@testing-library/react'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'

import type { Conversation } from '@/lib/conversations'
import { resetSession } from '@/lib/session-client'
import { type Call, json, SIGNED_IN, stubFetch } from '@/test/fixtures'

import { EnquiryThread } from './EnquiryThread'
import { ConversationHeader } from './ConversationHeader'
import { InboxView } from './InboxView'

vi.mock('next/navigation', () => ({ useRouter: () => ({ push: vi.fn(), replace: vi.fn(), refresh: vi.fn() }) }))

const THREAD = '/api/stores/s1/enquiries'
const at = (minute: number) => new Date(Date.UTC(2026, 10, 18, 5, minute)).toISOString()
const message = (id: string, role: 'buyer' | 'seller', content: string, minute: number, over: Record<string, unknown> = {}) => ({
  id,
  role,
  content,
  kind: 'text',
  created_at: at(minute),
  ...over,
})

// jsdom doesn't lay out or scroll: the message list's scrollTo is recorded so
// tests can tell when the thread jumped to the newest message.
const scrolled = vi.fn()
const originalScrollTo = Element.prototype.scrollTo

beforeEach(() => {
  resetSession()
  scrolled.mockClear()
  Element.prototype.scrollTo = scrolled as unknown as typeof Element.prototype.scrollTo
  Object.defineProperty(document, 'visibilityState', { configurable: true, get: () => 'visible' })
})

afterEach(() => {
  if (originalScrollTo) Element.prototype.scrollTo = originalScrollTo
  else delete (Element.prototype as { scrollTo?: unknown }).scrollTo
  delete (document as { visibilityState?: unknown }).visibilityState
})

/** A computer (a fine pointer: Enter sends) or a phone (Enter is a new line). */
function device(kind: 'computer' | 'phone') {
  vi.stubGlobal('matchMedia', (query: string) => ({
    matches: kind === 'computer' && query.includes('pointer: fine'),
    media: query,
    addEventListener: () => {},
    removeEventListener: () => {},
  }))
}

const box = async () => (await screen.findByLabelText('Your message')) as HTMLTextAreaElement
const sendButton = () => screen.getByRole('button', { name: 'Send' }) as HTMLButtonElement

describe('writing to a store', () => {
  it('shows a message the moment it is sent, marked Sending, then the stored copy in its place - never both', async () => {
    let release!: () => void
    const gate = new Promise<void>((resolve) => {
      release = resolve
    })
    let stored: Array<Record<string, unknown>> = []
    const stub = stubFetch({
      '/api/stores/session': json(SIGNED_IN),
      [THREAD]: async (c: Call) => {
        if (c.method === 'GET') return json({ messages: stored })
        await gate
        const id = (c.body as { client_msg_id: string }).client_msg_id
        stored = [message('m9', 'buyer', 'Hello there', 5, { client_msg_id: id })]
        return json({ ok: true, message: { id: 'm9' } }, 201)
      },
    })
    render(<EnquiryThread storeId="s1" storeName="Clanix" />)
    const input = await box()
    fireEvent.change(input, { target: { value: '  Hello there  ' } })
    fireEvent.click(sendButton())

    expect(screen.getByText('Hello there')).toBeTruthy()
    expect(screen.getByText('Sending…')).toBeTruthy()
    expect(input.value).toBe('')

    release()
    await waitFor(() => expect(stub.to(THREAD, 'GET').length).toBeGreaterThanOrEqual(2))
    await waitFor(() => expect(screen.queryByText('Sending…')).toBeNull())
    expect(screen.getAllByText('Hello there')).toHaveLength(1)
    expect(stub.to(THREAD, 'POST')[0]!.body).toMatchObject({ content: 'Hello there' })
  })

  it('waits for a message on its way before sending the next: a double tap or Enter cannot send twice', async () => {
    let release!: () => void
    const gate = new Promise<void>((resolve) => {
      release = resolve
    })
    const stub = stubFetch({
      '/api/stores/session': json(SIGNED_IN),
      [THREAD]: async (c: Call) => {
        if (c.method === 'GET') return json({ messages: [] })
        await gate
        return json({ ok: true, message: { id: `m${Math.random()}` } }, 201)
      },
    })
    render(<EnquiryThread storeId="s1" storeName="Clanix" />)
    const input = await box()
    fireEvent.change(input, { target: { value: 'Is it available?' } })
    fireEvent.click(sendButton())
    fireEvent.click(sendButton())

    // The next one is written while the first is still on its way.
    fireEvent.change(input, { target: { value: 'And in blue?' } })
    expect(sendButton().disabled).toBe(true)
    fireEvent.keyDown(input, { key: 'Enter' })
    fireEvent.submit(input.closest('form')!)
    expect(stub.to(THREAD, 'POST')).toHaveLength(1)

    release()
    await waitFor(() => expect(sendButton().disabled).toBe(false))
    fireEvent.click(sendButton())
    await waitFor(() => expect(stub.to(THREAD, 'POST')).toHaveLength(2))
    expect(stub.to(THREAD, 'POST').map((c) => (c.body as { content: string }).content)).toEqual(['Is it available?', 'And in blue?'])
  })

  it('on a computer Enter sends and Shift+Enter is a new line; on a phone Enter is a new line', async () => {
    device('computer')
    const stub = stubFetch({
      '/api/stores/session': json(SIGNED_IN),
      [THREAD]: (c: Call) => (c.method === 'GET' ? json({ messages: [] }) : json({ ok: true, message: { id: 'm9' } }, 201)),
    })
    const { unmount } = render(<EnquiryThread storeId="s1" storeName="Clanix" />)
    let input = await box()
    fireEvent.change(input, { target: { value: 'First line' } })
    fireEvent.keyDown(input, { key: 'Enter', shiftKey: true })
    expect(stub.to(THREAD, 'POST')).toHaveLength(0)
    fireEvent.keyDown(input, { key: 'Enter' })
    await waitFor(() => expect(stub.to(THREAD, 'POST')).toHaveLength(1))
    unmount()

    device('phone')
    render(<EnquiryThread storeId="s1" storeName="Clanix" />)
    input = await box()
    fireEvent.change(input, { target: { value: 'On a phone' } })
    fireEvent.keyDown(input, { key: 'Enter' })
    expect(stub.to(THREAD, 'POST')).toHaveLength(1)
    fireEvent.click(sendButton())
    await waitFor(() => expect(stub.to(THREAD, 'POST')).toHaveLength(2))
  })

  it('will not send an empty message, or one too short to be a question', async () => {
    const stub = stubFetch({ '/api/stores/session': json(SIGNED_IN), [THREAD]: json({ messages: [] }) })
    render(<EnquiryThread storeId="s1" storeName="Clanix" />)
    const input = await box()
    expect(sendButton().disabled).toBe(true)
    fireEvent.change(input, { target: { value: '   a   ' } })
    expect(sendButton().disabled).toBe(true)
    fireEvent.keyDown(input, { key: 'Enter' })
    expect(stub.to(THREAD, 'POST')).toHaveLength(0)
  })

  it('brings a failed message, with its reason and Retry, into view', async () => {
    stubFetch({
      '/api/stores/session': json(SIGNED_IN),
      [THREAD]: (c: Call) =>
        c.method === 'GET'
          ? json({ messages: [] })
          : json({ error: { code: 'RATE_LIMITED', message: 'Too many tries.' } }, 429),
    })
    render(<EnquiryThread storeId="s1" storeName="Clanix" />)
    fireEvent.change(await box(), { target: { value: 'Can you deliver it this evening?' } })
    fireEvent.click(sendButton())
    // Once to the message as it is sent...
    await waitFor(() => expect(scrolled).toHaveBeenCalledTimes(1))
    await screen.findByRole('button', { name: 'Retry' })
    // ...and again once it has grown by its reason and its Retry.
    await waitFor(() => expect(scrolled).toHaveBeenCalledTimes(2))
  })

  it('a refusal is not retried - the buyer gets the message back to change it', async () => {
    const stub = stubFetch({
      '/api/stores/session': json(SIGNED_IN),
      [THREAD]: (c: Call) =>
        c.method === 'GET'
          ? json({ messages: [] })
          : json({ error: { code: 'STORE_NOT_OPEN', message: "Clanix isn't open right now." } }, 409),
    })
    render(<EnquiryThread storeId="s1" storeName="Clanix" />)
    const input = await box()
    fireEvent.change(input, { target: { value: 'Is it in stock?' } })
    fireEvent.click(sendButton())
    expect((await screen.findByRole('alert')).textContent).toContain("Not sent - Clanix isn't open right now.")
    expect(screen.queryByRole('button', { name: 'Retry' })).toBeNull()

    fireEvent.click(screen.getByRole('button', { name: 'Edit' }))
    expect(input.value).toBe('Is it in stock?')
    expect(screen.queryByRole('alert')).toBeNull()
    expect(stub.to(THREAD, 'POST')).toHaveLength(1)
  })

  it('keeps what the buyer was writing when they look at the product and come back', async () => {
    stubFetch({ '/api/stores/session': json(SIGNED_IN), [THREAD]: json({ messages: [] }) })
    const thread = <EnquiryThread storeId="s1" storeName="Clanix" listingId="l1" productName="Samsung A15" />
    const { unmount } = render(thread)
    fireEvent.change(await box(), { target: { value: 'Is the blue one' } })
    unmount()
    render(thread)
    expect((await box()).value).toBe('Is the blue one')
  })

  it('an empty conversation suggests how to start, and a suggestion fills the box', async () => {
    stubFetch({ '/api/stores/session': json(SIGNED_IN), [THREAD]: json({ messages: [] }) })
    render(<EnquiryThread storeId="s1" storeName="Clanix" listingId="l1" productName="Samsung A15" />)
    expect(await screen.findByText('Ask about Samsung A15')).toBeTruthy()
    fireEvent.click(screen.getByRole('button', { name: 'Is it still available?' }))
    expect((await box()).value).toBe('Is it still available?')
  })
})

describe('reading a conversation', () => {
  it('opens at the newest message, then follows new ones only while the buyer is at the bottom', async () => {
    let thread = [message('m1', 'buyer', 'Is it in stock?', 0), message('m2', 'seller', 'Yes, two left.', 1)]
    const stub = stubFetch({ '/api/stores/session': json(SIGNED_IN), [THREAD]: () => json({ messages: thread }) })
    let later = 0
    const realNow = Date.now.bind(Date)
    vi.spyOn(Date, 'now').mockImplementation(() => realNow() + later)
    const readAgain = async () => {
      // Back on the tab: the thread is read again (and every 20 seconds).
      const reads = stub.to(THREAD, 'GET').length
      later += 10_000
      act(() => {
        document.dispatchEvent(new Event('visibilitychange'))
      })
      await waitFor(() => expect(stub.to(THREAD, 'GET').length).toBe(reads + 1))
    }

    render(<EnquiryThread storeId="s1" storeName="Clanix" />)
    await screen.findByText('Yes, two left.')
    // Opened at the newest message.
    await waitFor(() => expect(scrolled).toHaveBeenCalledTimes(1))

    // The buyer scrolls up to read; the store answers meanwhile.
    const log = screen.getByRole('log', { name: 'Messages with Clanix' }) as HTMLOListElement
    Object.defineProperty(log, 'scrollHeight', { configurable: true, value: 4000 })
    Object.defineProperty(log, 'clientHeight', { configurable: true, value: 800 })
    log.scrollTop = 0
    fireEvent.scroll(log)
    thread = [...thread, message('m3', 'seller', 'Do you want it delivered?', 2)]
    await readAgain()
    await screen.findByText('Do you want it delivered?')
    // Not pulled down while reading: a button says there is more.
    const more = await screen.findByRole('button', { name: 'New messages' })
    expect(scrolled).toHaveBeenCalledTimes(1)
    fireEvent.click(more)
    expect(scrolled).toHaveBeenCalledTimes(2)
    expect(screen.queryByRole('button', { name: 'New messages' })).toBeNull()

    // At the bottom again, the next answer is followed.
    log.scrollTop = 3200
    fireEvent.scroll(log)
    thread = [...thread, message('m4', 'seller', 'Delivery is KES 200.', 3)]
    await readAgain()
    await screen.findByText('Delivery is KES 200.')
    await waitFor(() => expect(scrolled).toHaveBeenCalledTimes(3))
    expect(screen.queryByRole('button', { name: 'New messages' })).toBeNull()
  })

  it("draws the buyer's and the store's messages apart, in turns, with the store's sign and the times", async () => {
    stubFetch({
      '/api/stores/session': json(SIGNED_IN),
      [THREAD]: json({
        messages: [
          message('m1', 'buyer', 'Is it in stock?', 0),
          message('m2', 'buyer', 'And the charger?', 1),
          message('m3', 'seller', 'Yes, both.', 30),
        ],
      }),
    })
    render(<EnquiryThread storeId="s1" storeName="Clanix" />)
    const log = await screen.findByRole('log', { name: 'Messages with Clanix' })
    await screen.findByText('Yes, both.')
    const turns = [...log.querySelectorAll('li > ol > li')]
    expect(turns.map((t) => t.textContent)).toEqual([
      // Two messages a minute apart are one turn, under one time.
      'Is it in stock?And the charger?You · Sent · 08:01',
      'CYes, both.Clanix · 08:30',
    ])
  })

  it("shows the buyer's order with the store step by step between the messages, each opening the order", async () => {
    const at = (minute: number) => `2026-11-18T05:${String(minute).padStart(2, '0')}:00Z`
    stubFetch({
      '/api/stores/session': json(SIGNED_IN),
      [THREAD]: json({
        messages: [message('m1', 'buyer', 'Do you have it in black?', 0), message('m2', 'seller', 'Yes, sent the offer.', 20)],
        steps: [
          { id: 'e1', order_id: 'o1', reference: 'BK-1001', kind: 'submitted', label: 'You sent an order request', created_at: at(5) },
          { id: 'e2', order_id: 'o1', reference: 'BK-1001', kind: 'seller_accepted', label: 'The store accepted your order', created_at: at(19) },
        ],
      }),
    })
    render(<EnquiryThread storeId="s1" storeName="Clanix" />)
    await screen.findByText('Yes, sent the offer.')
    // Consecutive steps of the same order share one compact timeline card:
    // the order reference is printed once, and both steps sit inside it.
    const groups = screen.getAllByTestId('order-group')
    expect(groups).toHaveLength(1)
    expect(screen.getAllByText('Order BK-1001')).toHaveLength(1)
    expect(groups[0]!.textContent).toContain('You sent an order request')
    expect(groups[0]!.textContent).toContain('The store accepted your order')
    const steps = screen.getAllByTestId('order-step')
    expect(steps).toHaveLength(2)
    expect(steps.map((s) => s.querySelector('a')!.getAttribute('href'))).toEqual(['/store/orders/o1', '/store/orders/o1'])
    // Order between messages is kept: group sits after the buyer's message and before the reply.
    const log = screen.getByRole('log', { name: 'Messages with Clanix' })
    const text = log.textContent ?? ''
    expect(text.indexOf('Do you have it in black?')).toBeLessThan(text.indexOf('Order BK-1001'))
    expect(text.indexOf('The store accepted your order')).toBeLessThan(text.indexOf('Yes, sent the offer.'))
  })

  it('invites a buyer who has messaged the store to review it right inside the chat', async () => {
    stubFetch({
      '/api/stores/session': json(SIGNED_IN),
      [THREAD]: json({
        messages: [message('m1', 'buyer', 'Is it in stock?', 0)],
      }),
    })
    render(<EnquiryThread storeId="s1" storeName="Clanix" />)
    const prompt = await screen.findByRole('button', { name: 'You can review Clanix' })
    fireEvent.click(prompt)
    expect(screen.getByRole('dialog', { name: 'Review Clanix' })).toBeTruthy()
  })
})

describe("the buyer's messages from every store", () => {
  const conversation = (over: Partial<Conversation> = {}): Conversation => ({
    key: 'store:s1',
    store: { id: 's1', slug: 'clanix', name: 'Clanix', logo: null },
    product: null,
    last: { text: 'Yes, two left.', from: 'seller', at: at(1) },
    href: '/store/clanix/messages',
    ...over,
  })

  it("lists each conversation with its store, what it is about and its last line, each opening on its store's page", async () => {
    const stub = stubFetch({
      '/api/stores/session': json(SIGNED_IN),
      '/api/stores/conversations': json({
        conversations: [
          conversation(),
          conversation({
            key: 'product:l1',
            store: { id: 's2', slug: 'java', name: 'Java', logo: null },
            product: { id: 'l1', name: 'Office chair', image: null },
            last: { text: 'Do you deliver?', from: 'buyer', at: at(0) },
            href: '/store/java/messages?product=l1',
          }),
        ],
        partial: false,
      }),
    })
    render(<InboxView />)
    const rows = await screen.findAllByTestId('conversation')
    expect(rows.map((r) => r.getAttribute('href'))).toEqual(['/store/clanix/messages', '/store/java/messages?product=l1'])
    expect(rows[0]!.textContent).toContain('Clanix')
    expect(rows[0]!.textContent).toContain('Store conversation')
    expect(rows[0]!.textContent).toContain('Yes, two left.')
    expect(rows[1]!.textContent).toContain('About Office chair')
    expect(rows[1]!.textContent).toContain('You: Do you deliver?')
    expect(stub.to('/api/stores/conversations')[0]!.url).toBe('/api/stores/conversations?user=u1')
  })

  it('says when there are none yet, and how a conversation starts', async () => {
    stubFetch({
      '/api/stores/session': json(SIGNED_IN),
      '/api/stores/conversations': json({ conversations: [], partial: false }),
    })
    render(<InboxView />)
    expect(await screen.findByRole('heading', { name: 'No conversations yet' })).toBeTruthy()
  })

  it('says what went wrong, Try again reads the list again, and an incomplete list says so', async () => {
    let attempt = 0
    stubFetch({
      '/api/stores/session': json(SIGNED_IN),
      '/api/stores/conversations': () =>
        ++attempt === 1
          ? json({ error: { code: 'API_UNREACHABLE', message: "Couldn't reach BROKA." } }, 503)
          : json({ conversations: [conversation()], partial: true }),
    })
    render(<InboxView />)
    expect((await screen.findByRole('alert')).textContent).toContain("Couldn't reach BROKA.")
    fireEvent.click(screen.getByRole('button', { name: 'Try again' }))
    expect(await screen.findByTestId('conversation')).toBeTruthy()
    expect(screen.getByRole('status').textContent).toContain("Some conversations couldn't be loaded just now.")
  })

  it('asks a signed-out visitor to sign in, and reads no conversations', async () => {
    const stub = stubFetch({ '/api/stores/session': json({ signed_in: false }) })
    render(<InboxView />)
    expect(await screen.findByRole('heading', { name: 'Sign in to see your messages' })).toBeTruthy()
    expect(stub.to('/api/stores/conversations')).toHaveLength(0)
  })
})

describe('ConversationHeader deal tools', () => {
  const baseStore = {
    id: 's1',
    slug: 'clanix',
    name: 'Clanix',
    logo: null,
    href: '/store/clanix',
    shopHref: '/store/clanix/shop',
  }
  const back = { href: '/store/clanix', label: 'Back to Clanix' }

  it('offers a WhatsApp chat link alongside Escrow when the seller set whatsapp_phone, with reply time', () => {
    render(<ConversationHeader store={{ ...baseStore, whatsappPhone: '+254712345678' }} product={null} back={back} responseMinutes={20} />)
    const wa = screen.getByTestId('chat-whatsapp')
    expect(wa.getAttribute('href')).toMatch(/^https:\/\/wa\.me\/254712345678\?text=/)
    expect(wa.getAttribute('target')).toBe('_blank')
    expect(wa.getAttribute('rel')).toContain('noopener')
    expect(wa.getAttribute('rel')).toContain('noreferrer')
    expect(screen.getByText('Usually replies in about 20 min')).toBeTruthy()
  })

  it('keeps WhatsApp hidden when the seller did not opt in, and never falls back to other numbers', () => {
    render(<ConversationHeader store={{ ...baseStore, whatsappPhone: null }} product={null} back={back} />)
    expect(screen.queryByTestId('chat-whatsapp')).toBeNull()
    expect(screen.getByText('Store on BROKA')).toBeTruthy()
  })
})

describe('mobile chat background', () => {
  // The chat canvas shows BrandBackground's constellation poster through the
  // message list; an opaque panel/thread fill paints over it (regression from
  // the 100dvh layout change). Header and composer stay solid so scrolling
  // bubbles never bleed through them.
  it('lets the constellation background show through the phone message area', async () => {
    const { readFileSync } = await import('node:fs')
    const { resolve } = await import('node:path')
    const css = readFileSync(resolve(process.cwd(), 'src/components/messaging.module.css'), 'utf8')
    const mobile = css.slice(css.lastIndexOf('@media (max-width: 860px)'))
    const ruleBody = (selector: string) => {
      const m = mobile.match(new RegExp(`${selector.replace('.', '\\.')}\\s*\\{([^}]*)\\}`))
      expect(m, `${selector} rule in mobile media query`).toBeTruthy()
      return m![1]!
    }
    expect(ruleBody('.chatPanel')).not.toMatch(/background\s*:\s*#080b16/i)
    expect(ruleBody('.thread')).not.toMatch(/background\s*:\s*#080b16/i)
    expect(ruleBody('.chatTop')).toMatch(/background\s*:\s*#/)
    expect(ruleBody('.composer')).toMatch(/background\s*:\s*#/)
  })
})
