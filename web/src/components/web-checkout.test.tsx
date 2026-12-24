import { fireEvent, render, screen, waitFor } from '@testing-library/react'
import { beforeEach, describe, expect, it, vi } from 'vitest'

import { cart } from '@/lib/cart'
import { directoryView } from '@/lib/escrow-providers'
import directoryFixture from '@/test/escrow-directory.json'
import { resetSession } from '@/lib/session-client'
import { json, SIGNED_IN, stubFetch } from '@/test/fixtures'

import { CheckoutView } from './CheckoutView'
import { SignInPanel } from './SignInPanel'

const push = vi.fn()
vi.mock('next/navigation', () => ({ useRouter: () => ({ push }) }))

// Before each, not after: a test's components are still mounted when it ends.
beforeEach(() => {
  cart.reset()
  resetSession()
  push.mockReset()
})

const ANDROID_UA = 'Mozilla/5.0 (Linux; Android 14; SM-A145F) AppleWebKit/537.36 Chrome/124 Mobile Safari/537.36'
const IPHONE_UA = 'Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 Version/17.0 Mobile/15E148 Safari/604.1'
const IPAD_UA = 'Mozilla/5.0 (iPad; CPU OS 17_0 like Mac OS X) AppleWebKit/605.1.15 Version/17.0 Mobile/15E148 Safari/604.1'
const DESKTOP_UA = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 Chrome/124.0 Safari/537.36'

function userAgent(ua: string) {
  vi.spyOn(window.navigator, 'userAgent', 'get').mockReturnValue(ua)
}

const store = {
  storeId: 's1',
  storeName: 'Clanix',
  storePath: '/store/clanix',
  cartPath: '/store/clanix/cart',
  storeUrl: 'https://broka.co.ke/store/clanix',
}
const on = { enabled: true, accepting: true }
const line = { id: 'p1', name: 'Samsung A15', price: 15000, unit: null, image: null, emoji: '📱', href: '/store/clanix/p/p1', max: 3 }

describe('SignInPanel', () => {
  const type = (label: string | RegExp, value: string) =>
    fireEvent.change(screen.getByLabelText(label), { target: { value } })
  const click = (name: string) => fireEvent.click(screen.getByRole('button', { name }))

  it('signs an existing account in with a code, with no password and no app', async () => {
    const stub = stubFetch({
      '/api/stores/session/code': json({ phone: '+254712345678', account_exists: true, expires_in_seconds: 300 }),
      '/api/stores/session/verify': json(SIGNED_IN),
    })
    const onSignedIn = vi.fn()
    render(<SignInPanel onSignedIn={onSignedIn} />)

    expect((screen.getByRole('button', { name: 'Send me a code' }) as HTMLButtonElement).disabled).toBe(true)
    type('Phone number', '0712345678')
    click('Send me a code')
    expect(await screen.findByLabelText('Code')).toBeTruthy()
    expect(screen.getAllByTestId('otp-cell')).toHaveLength(6)
    expect(stub.to('/api/stores/session/code')[0]!.body).toEqual({ phone: '0712345678' })
    expect(stub.to('/api/stores/session/code')[0]!.headers['x-broka-web']).toBe('1')
    // Not a test environment: no code on the screen.
    expect(screen.queryByTestId('dev-code')).toBeNull()

    type('Code', '123456')
    click('Verify')
    await waitFor(() => expect(onSignedIn).toHaveBeenCalledWith(SIGNED_IN.user))
    expect(stub.to('/api/stores/session/verify')[0]!.body).toEqual({ phone: '0712345678', code: '123456' })
  })

  it('renders six accessible-entry OTP cells by default and verifies a pasted code', async () => {
    const stub = stubFetch({
      '/api/stores/session/code': json({ account_exists: true }),
      '/api/stores/session/verify': json(SIGNED_IN),
    })
    const onSignedIn = vi.fn()
    render(<SignInPanel onSignedIn={onSignedIn} />)
    type('Phone number', '0712345678')
    click('Send me a code')

    const field = (await screen.findByLabelText('Code')) as HTMLInputElement
    expect(field.getAttribute('autocomplete')).toBe('one-time-code')
    expect(field.getAttribute('maxlength')).toBe('6')
    expect(screen.getByRole('heading', { name: 'Enter the code' })).toBeTruthy()
    expect(screen.getAllByTestId('otp-cell')).toHaveLength(6)
    expect((screen.getByRole('button', { name: 'Verify' }) as HTMLButtonElement).disabled).toBe(true)

    fireEvent.change(field, { target: { value: '12a34567' } })
    expect(screen.getAllByTestId('otp-cell').map((cell) => cell.textContent)).toEqual(['1', '2', '3', '4', '5', '6'])
    click('Verify')
    await waitFor(() => expect(onSignedIn).toHaveBeenCalledWith(SIGNED_IN.user))
    expect(stub.to('/api/stores/session/verify')[0]!.body).toEqual({ phone: '0712345678', code: '123456' })
  })

  it('shows the code only when the API sends one - a test environment', async () => {
    stubFetch({ '/api/stores/session/code': json({ account_exists: false, debug_code: '482913' }) })
    render(<SignInPanel />)
    type('Phone number', '0712345678')
    click('Send me a code')
    expect((await screen.findByTestId('dev-code')).textContent).toContain('482913')
  })

  it('a wrong code says so and signs nobody in', async () => {
    stubFetch({
      '/api/stores/session/code': json({ account_exists: true }),
      '/api/stores/session/verify': json({ error: { code: 'HTTP_400', message: 'Invalid or expired code' } }, 400),
    })
    const onSignedIn = vi.fn()
    render(<SignInPanel onSignedIn={onSignedIn} />)
    type('Phone number', '0712345678')
    click('Send me a code')
    await screen.findByLabelText('Code')
    type('Code', '000000')
    click('Verify')
    expect((await screen.findByRole('alert')).textContent).toBe('Invalid or expired code')
    expect(onSignedIn).not.toHaveBeenCalled()
  })

  it('takes the texted code from the browser where it can read it, and keeps one-time-code autofill', async () => {
    // Chrome on Android (WebOTP): the text ends "@broka.co.ke #654321".
    const get = vi.fn().mockResolvedValue({ type: 'otp', code: '654321' })
    vi.stubGlobal('OTPCredential', function OTPCredential() {})
    Object.defineProperty(window.navigator, 'credentials', { value: { get }, configurable: true })
    try {
      const stub = stubFetch({
        '/api/stores/session/code': json({ account_exists: true }),
        '/api/stores/session/verify': json(SIGNED_IN),
      })
      const onSignedIn = vi.fn()
      render(<SignInPanel onSignedIn={onSignedIn} />)
      type('Phone number', '0712345678')
      click('Send me a code')
      const field = (await screen.findByLabelText('Code')) as HTMLInputElement
      expect(field.getAttribute('autocomplete')).toBe('one-time-code')
      await waitFor(() => expect(onSignedIn).toHaveBeenCalledWith(SIGNED_IN.user))
      expect(get.mock.calls[0]![0]).toMatchObject({ otp: { transport: ['sms'] } })
      expect(stub.to('/api/stores/session/verify')[0]!.body).toEqual({ phone: '0712345678', code: '654321' })
    } finally {
      vi.unstubAllGlobals()
      Reflect.deleteProperty(window.navigator, 'credentials')
    }
  })

  it('a new number gives a name and accepts the Terms, and continues as a guest - nothing ticked for them', async () => {
    const stub = stubFetch({
      '/api/stores/session/code': json({ account_exists: false }),
      '/api/stores/session/verify': json({ signed_in: false, needs_account: true }),
      '/api/stores/session/account': json(SIGNED_IN, 201),
    })
    const onSignedIn = vi.fn()
    render(<SignInPanel onSignedIn={onSignedIn} />)
    type('Phone number', '0722000111')
    click('Send me a code')
    await screen.findByLabelText('Code')
    type('Code', '123456')
    click('Verify')
    expect(await screen.findByRole('heading', { name: 'Continue as a guest' })).toBeTruthy()
    // No password, no registration: a name and the declarations.
    expect(screen.queryByLabelText(/password/i)).toBeNull()
    expect(screen.getByText(/No password or BROKA account needed/)).toBeTruthy()

    // The documents are linked, and open in their own tab so the form stays.
    const terms = screen.getByRole('link', { name: 'Terms of Use and Service' })
    expect(terms.getAttribute('href')).toBe('/store/legal/terms')
    expect(terms.getAttribute('target')).toBe('_blank')
    expect(screen.getByRole('link', { name: 'Privacy Policy' }).getAttribute('href')).toBe('/store/legal/privacy')
    for (const box of screen.getAllByRole('checkbox')) expect((box as HTMLInputElement).checked).toBe(false)

    // A name alone is not enough.
    type('Your name', 'Amina Wanjiru')
    click('Continue')
    expect((await screen.findByRole('alert')).textContent).toBe('Tick all three boxes to continue.')
    expect(stub.to('/api/stores/session/account')).toHaveLength(0)

    fireEvent.click(screen.getByLabelText('I am at least 18 years old.'))
    fireEvent.click(screen.getByLabelText(/I agree to BROKA/))
    fireEvent.click(screen.getByLabelText(/I have read BROKA/))
    click('Continue')
    await waitFor(() => expect(onSignedIn).toHaveBeenCalledWith(SIGNED_IN.user))
    expect(stub.to('/api/stores/session/account')[0]!.body).toEqual({
      name: 'Amina Wanjiru',
      age_confirmed: true,
      terms_accepted: true,
      privacy_acknowledged: true,
    })
  })

  it('when the proof of the phone has lapsed, goes back to the number instead of failing quietly', async () => {
    stubFetch({
      '/api/stores/session/code': json({ account_exists: false }),
      '/api/stores/session/verify': json({ signed_in: false, needs_account: true }),
      '/api/stores/session/account': json(
        { error: { code: 'PHONE_NOT_VERIFIED', message: 'Verify your phone number again to continue.' } },
        400,
      ),
    })
    render(<SignInPanel />)
    type('Phone number', '0722000111')
    click('Send me a code')
    await screen.findByLabelText('Code')
    type('Code', '123456')
    click('Verify')
    await screen.findByLabelText('Your name')
    type('Your name', 'Amina Wanjiru')
    fireEvent.click(screen.getByLabelText('I am at least 18 years old.'))
    fireEvent.click(screen.getByLabelText(/I agree to BROKA/))
    fireEvent.click(screen.getByLabelText(/I have read BROKA/))
    click('Continue')
    expect((await screen.findByRole('alert')).textContent).toBe('Verify your phone number again to continue.')
    expect(screen.getByLabelText('Phone number')).toBeTruthy()
  })
})

describe('checkout with store orders on', () => {
  describe.each([
    ['an Android phone', ANDROID_UA],
    ['an iPhone', IPHONE_UA],
    ['an iPad', IPAD_UA],
    ['a computer', DESKTOP_UA],
  ])('on %s', (_device: string, ua: string) => {
    const noAppTalk = () => {
      const text = document.body.textContent ?? ''
      expect(text).not.toMatch(/Android/)
      expect(text).not.toContain('Agree with the store in the BROKA app')
      expect(text).not.toContain('Get the Android app')
      expect(screen.queryByText('Copy the store link')).toBeNull()
    }

    it('asks for a phone code to sign in, and never to install or open the app', async () => {
      userAgent(ua)
      stubFetch({ '/api/stores/session': json({ signed_in: false }) })
      cart.add('s1', line, 2)
      render(<CheckoutView {...store} ordering={on} />)
      expect(await screen.findByTestId('sign-in')).toBeTruthy()
      noAppTalk()
      // The cart is as the buyer left it.
      expect(screen.getByTestId('cart-total').textContent).toBe('KES 30,000')
    })

    it('shows the order form once signed in', async () => {
      userAgent(ua)
      stubFetch({ '/api/stores/session': json(SIGNED_IN) })
      cart.add('s1', line, 2)
      render(<CheckoutView {...store} ordering={on} />)
      expect(await screen.findByTestId('web-checkout')).toBeTruthy()
      expect(screen.getByTestId('send-order').textContent).toBe('Send order request')
      noAppTalk()
    })
  })

  it('says plainly what happens next, and that BROKA takes no payment', async () => {
    stubFetch({ '/api/stores/session': json(SIGNED_IN) })
    cart.add('s1', line)
    render(<CheckoutView {...store} ordering={on} />)
    const form = await screen.findByTestId('web-checkout')
    expect(form.textContent).toContain('BROKA does not take or hold the payment')
    expect(form.textContent).toContain("Sending this doesn't pay for anything or commit you")
    expect(screen.getByTestId('confirm-note').textContent).toContain('order request arrives in your chat')
  })

  it('sends products and quantities with the preferred payment, with one key for the attempt, and opens the chat card', async () => {
    const stub = stubFetch({
      '/api/stores/session': json(SIGNED_IN),
      '/api/stores/s1/orders': json({ id: 'o9' }, 201),
    })
    cart.add('s1', line, 2)
    render(<CheckoutView {...store} ordering={on} escrow={directoryView(directoryFixture)} />)
    fireEvent.change(await screen.findByLabelText('Delivery address'), { target: { value: 'Kilimani, opposite Yaya Centre' } })
    const escrowRadio = screen.getByLabelText(/Escrow/) as HTMLInputElement
    expect(escrowRadio.checked).toBe(true)
    fireEvent.click(screen.getByTestId('send-order'))

    await waitFor(() => expect(push).toHaveBeenCalledWith('/store/clanix/messages?order=o9'))
    const sent = stub.to('/api/stores/s1/orders', 'POST')
    expect(sent).toHaveLength(1)
    expect(sent[0]!.headers['x-broka-web']).toBe('1')
    expect(sent[0]!.headers['x-idempotency-key']).toMatch(/^[A-Za-z0-9_-]{8,64}$/)
    expect(sent[0]!.body).toEqual({
      items: [{ listing_id: 'p1', quantity: 2 }],
      fulfilment: 'delivery',
      delivery_address: 'Kilimani, opposite Yaya Centre',
      contact_phone: '+254712345678',
      payment_arrangement: 'independent_escrow',
      payment_provider_id: 'kenyaescrow',
    })
    // A price or a total is the API's to work out, never the browser's.
    expect(JSON.stringify(sent[0]!.body)).not.toMatch(/price|total/i)
    // The cart has become an order.
    expect(cart.lines('s1')).toEqual([])
  })

  it('a double tap sends one order request', async () => {
    let release!: () => void
    const gate = new Promise<void>((resolve) => {
      release = resolve
    })
    const stub = stubFetch({
      '/api/stores/session': json(SIGNED_IN),
      '/api/stores/s1/orders': async () => {
        await gate
        return json({ id: 'o9' }, 201)
      },
    })
    cart.add('s1', line)
    render(<CheckoutView {...store} ordering={on} />)
    fireEvent.click(await screen.findByLabelText(/Collect from the store/))
    const send = screen.getByTestId('send-order')
    fireEvent.click(send)
    fireEvent.click(send)
    fireEvent.submit(screen.getByTestId('web-checkout'))
    release()
    await waitFor(() => expect(push).toHaveBeenCalledTimes(1))
    expect(stub.to('/api/stores/s1/orders', 'POST')).toHaveLength(1)
  })

  it('delivery needs an address, and nothing is sent without one', async () => {
    const stub = stubFetch({ '/api/stores/session': json(SIGNED_IN) })
    cart.add('s1', line)
    render(<CheckoutView {...store} ordering={on} />)
    fireEvent.click(await screen.findByTestId('send-order'))
    expect((await screen.findByTestId('checkout-error')).textContent).toContain('Add a delivery address')
    expect(stub.to('/api/stores/s1/orders')).toHaveLength(0)
  })

  it('collection needs no address, and the buyer can give a different phone number', async () => {
    const stub = stubFetch({
      '/api/stores/session': json(SIGNED_IN),
      '/api/stores/s1/orders': json({ id: 'o9' }, 201),
    })
    cart.add('s1', line)
    render(<CheckoutView {...store} ordering={on} escrow={directoryView(directoryFixture)} />)
    fireEvent.click(await screen.findByLabelText(/Collect from the store/))
    expect(screen.queryByLabelText('Delivery address')).toBeNull()
    const phone = screen.getByLabelText('Phone the store can reach you on') as HTMLInputElement
    // Until they type, it is the number on their account.
    expect(phone.value).toBe('+254712345678')
    fireEvent.change(phone, { target: { value: '0722000111' } })
    fireEvent.change(screen.getByLabelText('Anything the store should know? (optional)'), { target: { value: 'After 5pm' } })
    fireEvent.click(screen.getByTestId('send-order'))
    await waitFor(() => expect(push).toHaveBeenCalled())
    expect(stub.to('/api/stores/s1/orders')[0]!.body).toEqual({
      items: [{ listing_id: 'p1', quantity: 1 }],
      fulfilment: 'collection',
      contact_phone: '0722000111',
      note: 'After 5pm',
      payment_arrangement: 'independent_escrow',
      payment_provider_id: 'kenyaescrow',
    })
  })

  describe('texts about the order', () => {
    const preferences = (orderSms: boolean) =>
      json({
        preferences: {
          order_sms: { enabled: orderSms, chosen: false, category: 'transactional' },
          message_reminder_sms: { enabled: true, chosen: false, category: 'transactional' },
          browser_push: { enabled: false, chosen: false, category: 'transactional' },
          marketing_sms: { enabled: false, chosen: false, category: 'marketing' },
        },
        phone: '+254 7•• ••• 678',
        phone_verified: true,
        quiet_hours: { start: '21:00', end: '07:00', timezone: 'Africa/Nairobi' },
        browsers: [],
        web_push: { available: false },
      })

    it("shows the account's choice as it stands, and a box left as it was records nothing", async () => {
      const stub = stubFetch({
        '/api/stores/session': json(SIGNED_IN),
        '/api/stores/notifications/preferences': preferences(true),
        '/api/stores/s1/orders': json({ id: 'o9' }, 201),
      })
      cart.add('s1', line)
      render(<CheckoutView {...store} ordering={on} />)
      const box = (await screen.findByLabelText('Text me the important updates about my orders')) as HTMLInputElement
      expect(box.checked).toBe(true)
      expect(screen.getByTestId('order-texts').textContent).toMatch(/\+254 7•• ••• 678/)
      expect(screen.getByTestId('order-texts').textContent).toMatch(/never adverts/)
      fireEvent.click(await screen.findByLabelText(/Collect from the store/))
      fireEvent.click(screen.getByTestId('send-order'))
      await waitFor(() => expect(push).toHaveBeenCalledWith('/store/clanix/messages?order=o9'))
      // Ordering is not a new yes: nothing was written.
      expect(stub.to('/api/stores/notifications/preferences', 'POST')).toHaveLength(0)
    })

    it('a box the buyer unticked is saved as their choice, from the checkout, before the order goes', async () => {
      const stub = stubFetch({
        '/api/stores/session': json(SIGNED_IN),
        '/api/stores/notifications/preferences': (c) => (c.method === 'GET' ? preferences(true) : preferences(false)),
        '/api/stores/s1/orders': json({ id: 'o9' }, 201),
      })
      cart.add('s1', line)
      render(<CheckoutView {...store} ordering={on} />)
      fireEvent.click(await screen.findByLabelText('Text me the important updates about my orders'))
      fireEvent.click(screen.getByLabelText(/Collect from the store/))
      fireEvent.click(screen.getByTestId('send-order'))
      await waitFor(() => expect(push).toHaveBeenCalled())
      expect(stub.to('/api/stores/notifications/preferences', 'POST')[0]!.body).toEqual({ order_sms: false, source: 'checkout' })
      const order = stub.calls.findIndex((c) => c.url === '/api/stores/s1/orders')
      const choice = stub.calls.findIndex((c) => c.url === '/api/stores/notifications/preferences' && c.method === 'POST')
      expect(choice).toBeLessThan(order)
    })

    it("offers no box when the account's choice can't be read - nothing is guessed", async () => {
      stubFetch({ '/api/stores/session': json(SIGNED_IN) })
      cart.add('s1', line)
      render(<CheckoutView {...store} ordering={on} />)
      await screen.findByTestId('send-order')
      expect(screen.queryByTestId('order-texts')).toBeNull()
    })
  })

  it('defaults to direct payment and never sends an escrow arrangement or provider id when the directory is empty', async () => {
    const stub = stubFetch({
      '/api/stores/session': json(SIGNED_IN),
      '/api/stores/s1/orders': json({ id: 'o-direct' }, 201),
    })
    cart.add('s1', line)
    render(<CheckoutView {...store} ordering={on} escrow={undefined} />)
    await screen.findByTestId('web-checkout')
    const escrowRadio = screen.getByLabelText(/Escrow/) as HTMLInputElement
    const directRadio = screen.getByLabelText(/Pay the store directly/) as HTMLInputElement
    expect(escrowRadio.disabled).toBe(true)
    expect(escrowRadio.checked).toBe(false)
    expect(directRadio.checked).toBe(true)
    expect(screen.getByTestId('checkout-escrow-unavailable').textContent).toContain('Independent escrow is temporarily unavailable')
    expect(screen.queryByLabelText('Preferred escrow service')).toBeNull()

    fireEvent.click(screen.getByLabelText(/Collect from the store/))
    fireEvent.click(screen.getByTestId('send-order'))
    await waitFor(() => expect(push).toHaveBeenCalled())
    const body = stub.to('/api/stores/s1/orders', 'POST')[0]!.body as Record<string, unknown>
    expect(body.payment_arrangement).toBe('direct_to_seller')
    expect('payment_provider_id' in body).toBe(false)
  })

  it('defaults to a real provider when escrow providers arrive later, unless the buyer already picked direct', async () => {
    stubFetch({ '/api/stores/session': json(SIGNED_IN) })
    cart.add('s1', line)
    const { rerender } = render(<CheckoutView {...store} ordering={on} escrow={undefined} />)
    await screen.findByTestId('web-checkout')
    expect((screen.getByLabelText(/Escrow/) as HTMLInputElement).checked).toBe(false)

    // Providers load: before buyer touches anything, escrow becomes the valid default.
    rerender(<CheckoutView {...store} ordering={on} escrow={directoryView(directoryFixture)} />)
    await waitFor(() => expect((screen.getByLabelText(/Escrow/) as HTMLInputElement).checked).toBe(true))
    expect((screen.getByLabelText('Preferred escrow service') as HTMLSelectElement).value).toBe('kenyaescrow')

    // Buyer explicitly chooses direct; arrangement stays direct and no bogus provider is invented.
    fireEvent.click(screen.getByLabelText(/Pay the store directly/))
    expect((screen.getByLabelText(/Pay the store directly/) as HTMLInputElement).checked).toBe(true)

    // Separate mount: buyer picks direct BEFORE providers arrive -> async arrival never overrides them.
    cart.reset()
    cart.add('s1', line)
    const second = render(<CheckoutView {...store} storeId="s2" storePath="/store/other" ordering={on} escrow={undefined} />)
    await second.findByTestId('web-checkout')
    fireEvent.click(second.getByLabelText(/Pay the store directly/))
    second.rerender(<CheckoutView {...store} storeId="s2" storePath="/store/other" ordering={on} escrow={directoryView(directoryFixture)} />)
    expect((second.getByLabelText(/Pay the store directly/) as HTMLInputElement).checked).toBe(true)
    second.unmount()
  })

  it('credits the campaign link that brought the buyer, if they came by one', async () => {
    const stub = stubFetch({
      '/api/stores/session': json(SIGNED_IN),
      '/api/stores/s1/orders': json({ id: 'o9' }, 201),
    })
    localStorage.setItem('broka_attr_s1', JSON.stringify({ via: 'tiktok', c: 'krafty-token-1', at: Date.now() }))
    cart.add('s1', line)
    render(<CheckoutView {...store} ordering={on} />)
    fireEvent.click(await screen.findByLabelText(/Collect from the store/))
    fireEvent.click(screen.getByTestId('send-order'))
    await waitFor(() => expect(push).toHaveBeenCalled())
    expect(stub.to('/api/stores/s1/orders')[0]!.body).toMatchObject({ via: 'tiktok', campaign: 'krafty-token-1' })
  })

  it('ignores a campaign link from long ago', async () => {
    const stub = stubFetch({
      '/api/stores/session': json(SIGNED_IN),
      '/api/stores/s1/orders': json({ id: 'o9' }, 201),
    })
    const eightDaysAgo = Date.now() - 8 * 86_400_000
    localStorage.setItem('broka_attr_s1', JSON.stringify({ via: 'tiktok', c: 'krafty-token-1', at: eightDaysAgo }))
    cart.add('s1', line)
    render(<CheckoutView {...store} ordering={on} />)
    fireEvent.click(await screen.findByLabelText(/Collect from the store/))
    fireEvent.click(screen.getByTestId('send-order'))
    await waitFor(() => expect(push).toHaveBeenCalled())
    expect(stub.to('/api/stores/s1/orders')[0]!.body).not.toHaveProperty('campaign')
  })

  it("shows why the store refused, with the product's name, and keeps the cart", async () => {
    stubFetch({
      '/api/stores/session': json(SIGNED_IN),
      '/api/stores/s1/orders': json(
        { error: { code: 'ORDER_ITEM_OUT_OF_STOCK', message: 'Only 1 left.', listing_id: 'p1' } },
        409,
      ),
    })
    cart.add('s1', line, 2)
    render(<CheckoutView {...store} ordering={on} />)
    fireEvent.click(await screen.findByLabelText(/Collect from the store/))
    fireEvent.click(screen.getByTestId('send-order'))
    expect((await screen.findByTestId('checkout-error')).textContent).toBe('Samsung A15: Only 1 left.')
    expect(push).not.toHaveBeenCalled()
    expect(cart.lines('s1')).toHaveLength(1)
    // The buyer can fix the cart and send again.
    expect((screen.getByTestId('send-order') as HTMLButtonElement).disabled).toBe(false)
  })

  it('a retry after a dropped connection carries the same key, so it can only ever make one order', async () => {
    let attempt = 0
    const stub = stubFetch({
      '/api/stores/session': json(SIGNED_IN),
      '/api/stores/s1/orders': () =>
        ++attempt === 1
          ? json({ error: { code: 'API_UNREACHABLE', message: "Couldn't reach BROKA." } }, 503)
          : json({ id: 'o9' }, 201),
    })
    cart.add('s1', line)
    render(<CheckoutView {...store} ordering={on} />)
    fireEvent.click(await screen.findByLabelText(/Collect from the store/))
    fireEvent.click(screen.getByTestId('send-order'))
    expect((await screen.findByTestId('checkout-error')).textContent).toBe("Couldn't reach BROKA.")
    fireEvent.click(screen.getByTestId('send-order'))
    await waitFor(() => expect(push).toHaveBeenCalledWith('/store/clanix/messages?order=o9'))
    const keys = stub.to('/api/stores/s1/orders', 'POST').map((c) => c.headers['x-idempotency-key'])
    expect(keys).toHaveLength(2)
    expect(keys[0]).toBeTruthy()
    expect(keys[1]).toBe(keys[0])
  })

  it('keeps what the buyer typed when the page is reloaded', async () => {
    stubFetch({ '/api/stores/session': json(SIGNED_IN) })
    cart.add('s1', line)
    const first = render(<CheckoutView {...store} ordering={on} />)
    fireEvent.change(await screen.findByLabelText('Delivery address'), { target: { value: 'Westlands, Sarit Centre' } })
    fireEvent.change(screen.getByLabelText('Anything the store should know? (optional)'), { target: { value: 'Call at the gate' } })
    first.unmount()

    render(<CheckoutView {...store} ordering={on} />)
    expect(((await screen.findByLabelText('Delivery address')) as HTMLTextAreaElement).value).toBe('Westlands, Sarit Centre')
    expect((screen.getByLabelText('Anything the store should know? (optional)') as HTMLTextAreaElement).value).toBe('Call at the gate')
  })

  it("a store that paused orders says so, shows the owner's note, and keeps the cart", async () => {
    stubFetch({ '/api/stores/session': json(SIGNED_IN) })
    cart.add('s1', line)
    render(<CheckoutView {...store} ordering={{ enabled: true, accepting: false, pauseNote: 'Back on Monday.' }} />)
    const note = await screen.findByTestId('orders-paused')
    expect(note.textContent).toContain("Clanix isn't taking new orders right now.")
    expect(note.textContent).toContain('Back on Monday.')
    expect(screen.queryByTestId('send-order')).toBeNull()
    expect(cart.lines('s1')).toHaveLength(1)
  })

  it('with store orders off the page is the app handoff it always was, and asks for no session', () => {
    userAgent(IPHONE_UA)
    const stub = stubFetch({})
    cart.add('s1', line)
    render(<CheckoutView {...store} ordering={{ enabled: false, accepting: true }} />)
    expect(screen.getByText('Deals are agreed in the BROKA app for Android.')).toBeTruthy()
    expect(screen.getByText('Copy the store link')).toBeTruthy()
    expect(screen.queryByTestId('web-checkout')).toBeNull()
    expect(screen.queryByTestId('sign-in')).toBeNull()
    expect(stub.fn).not.toHaveBeenCalled()
  })
})
