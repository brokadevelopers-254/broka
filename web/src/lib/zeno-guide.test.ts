// lib/zeno-guide.ts: what the page reads of Zeno's escrow walkthrough, and above
// all what it does with the "Open <provider>" link. The link names a provider, the
// side the person is on and a domain; the page opens nothing from it until the
// provider is found in BROKA's own list and the id, the address and the domain
// agree. The same rules as the app's (flutter_app transaction_preparation.dart).
import { describe, expect, it } from 'vitest'

import { type EscrowProvider, UNDOCUMENTED_SETUP } from './escrow-providers'
import { ASSISTANT_PATH, assistantRequest, assistantTurn, CANNOT_CONFIRM, type GuideLink, guideRequest, guideTurn, latestStep, orderChoiceLabel, resolveGuideLink, stepOf } from './zeno-guide'

const provider = (id: string, name: string, domain: string, url = `https://${domain}/`): EscrowProvider => ({
  id,
  name,
  url,
  domain,
  reviewLabel: 'Under review: not yet verified by Broka',
  feeSummary: '',
  summary: '',
  warning: null,
  notToBeConfusedWith: null,
  setup: UNDOCUMENTED_SETUP,
  registrationRequired: null,
})

const LISTED = [
  provider('kenyaescrow', 'Kenya Escrow', 'kenyaescrow.com'),
  provider('kelele', 'Kelele', 'kelele.co.ke', 'https://kelele.co.ke/escrow.html'),
  provider('aminitrust', 'AminiTrust', 'aminitrust.com'),
  provider('tumalock', 'TumaLock', 'tumalock.com', 'https://www.tumalock.com/'),
]

const link = (over: Partial<GuideLink> = {}): GuideLink => ({
  label: 'Open Kenya Escrow',
  url: 'https://kenyaescrow.com/',
  providerId: 'kenyaescrow',
  role: 'buying',
  canonicalDomain: 'kenyaescrow.com',
  ...over,
})

describe("a turn's link", () => {
  const turnWith = (l: unknown) => guideTurn({ reply: 'Step 2 of 7 · Buying with Kenya Escrow', link: l })

  it('keeps which provider it opens, the side the person is on, and the domain', () => {
    const { link: got } = turnWith({
      label: 'Open Kenya Escrow',
      url: 'https://kenyaescrow.com/',
      provider_id: 'kenyaescrow',
      role: 'selling',
      canonical_domain: ' KenyaEscrow.com ',
    })
    expect(got).toEqual({
      label: 'Open Kenya Escrow',
      url: 'https://kenyaescrow.com/',
      providerId: 'kenyaescrow',
      role: 'selling',
      canonicalDomain: 'kenyaescrow.com',
    })
  })

  it('still reads a link from a server that predates them, naming nobody', () => {
    expect(turnWith({ label: 'Open', url: 'https://kenyaescrow.com' }).link).toEqual({
      label: 'Open',
      url: 'https://kenyaescrow.com',
      providerId: null,
      role: null,
      canonicalDomain: null,
    })
  })

  it('reads anything malformed as "not stated", never as a value to act on', () => {
    const got = turnWith({
      label: 'Open',
      url: 'https://kenyaescrow.com/',
      provider_id: '../kenyaescrow?x=1',
      role: 'admin',
      canonical_domain: 42,
    }).link
    expect([got?.providerId, got?.role, got?.canonicalDomain]).toEqual([null, null, null])
    for (const bad of ['Kenya Escrow', 'K', '1abc', 'a'.repeat(41), '', 7, null, {}]) {
      expect(turnWith({ label: 'Open', url: 'https://kenyaescrow.com/', provider_id: bad }).link?.providerId, String(bad)).toBeNull()
    }
    for (const bad of ['evil', 'a b.com', 'www.kenyaescrow.com/x', 'xn--abc.com', '', 5]) {
      expect(turnWith({ label: 'Open', url: 'https://kenyaescrow.com/', canonical_domain: bad }).link?.canonicalDomain, String(bad)).toBeNull()
    }
  })

  it('is dropped unless it is an https address on a plain host, with a label', () => {
    for (const url of [
      'http://kenyaescrow.com/',
      'javascript:alert(1)',
      'https://kenyaescrow.com@evil.example/',
      'https://kenyaescrow.com:8443/',
      'https://xn--kenyaescrw-8cf.com/',
      '//kenyaescrow.com/',
      '',
      5,
    ]) {
      expect(turnWith({ label: 'Open', url, provider_id: 'kenyaescrow' }).link, String(url)).toBeNull()
    }
    expect(turnWith({ label: '  ', url: 'https://kenyaescrow.com/' }).link).toBeNull()
    expect(turnWith(null).link).toBeNull()
    expect(turnWith('https://kenyaescrow.com/').link).toBeNull()
  })

  it('carries no action meant for the app, and bounds what it shows', () => {
    const turn = guideTurn({
      reply: 'Hello',
      action: { type: 'CALL', contact: 'x' },
      suggestions: ['A', ' ', 'B', 'C', 'D', 'E', 'F', 'G', 'H', 'I'],
    })
    expect(turn).not.toHaveProperty('action')
    expect(turn.suggestions).toEqual(['A', 'B', 'C', 'D', 'E', 'F', 'G', 'H'])
  })
})

describe('opening a link: the provider, the address and the domain must agree', () => {
  it('opens the listed provider the link names - and gives back the list\u2019s own record of it', () => {
    for (const p of LISTED) {
      const r = resolveGuideLink(LISTED, link({ providerId: p.id, url: p.url, canonicalDomain: p.domain, label: `Open ${p.name}` }))
      expect(r).toEqual({ ok: true, provider: p })
    }
  })

  it('opens the list\u2019s address, not another path the message carried', () => {
    const r = resolveGuideLink(LISTED, link({ url: 'https://kenyaescrow.com/some/other/page?utm=chat' }))
    expect(r.ok && r.provider.url).toBe('https://kenyaescrow.com/')
  })

  it('accepts the provider\u2019s www address, as the list does', () => {
    const r = resolveGuideLink(LISTED, link({ providerId: 'tumalock', url: 'https://www.tumalock.com/', canonicalDomain: 'tumalock.com' }))
    expect(r.ok && r.provider.id).toBe('tumalock')
  })

  it.each<[string, Partial<GuideLink>, string]>([
    ['a provider the list does not have', { providerId: 'econfirm', url: 'https://econfirm.co.ke/', canonicalDomain: 'econfirm.co.ke' }, "That provider isn't on Broka's list, so it was not opened."],
    ['a retired provider', { providerId: 'lipasafe', url: 'https://lipasafe.co.ke/', canonicalDomain: 'lipasafe.co.ke' }, "That provider isn't on Broka's list, so it was not opened."],
    ['the suspended look-alike', { providerId: 'escrowkenya', url: 'https://escrowkenya.com/', canonicalDomain: 'escrowkenya.com' }, "That provider isn't on Broka's list, so it was not opened."],
    ['an address on another domain than the provider\u2019s', { url: 'https://kenyaescrow.com.evil.example/' }, "That link doesn't match Kenya Escrow's official website, so it was not opened."],
    ['an address on another listed provider\u2019s domain', { url: 'https://aminitrust.com/' }, "That link doesn't match Kenya Escrow's official website, so it was not opened."],
    ['the look-alike for Kenya Escrow', { url: 'https://escrowkenya.com/' }, "That link doesn't match Kenya Escrow's official website, so it was not opened."],
    ['a canonical domain that is not the list\u2019s for that provider', { canonicalDomain: 'kelele.co.ke' }, "That link doesn't match Kenya Escrow's official website, so it was not opened."],
    ['an address that agrees with its own domain but not the provider', { url: 'https://evil.example/', canonicalDomain: 'evil.example' }, "That link doesn't match Kenya Escrow's official website, so it was not opened."],
    ['a look-alike for a new provider', { providerId: 'tumalock', url: 'https://tumalock.co.ke/', canonicalDomain: 'tumalock.com' }, "That link doesn't match TumaLock's official website, so it was not opened."],
    ['user-info hiding another host', { providerId: 'aminitrust', url: 'https://aminitrust.com@evil.example/', canonicalDomain: 'aminitrust.com' }, "That link doesn't match AminiTrust's official website, so it was not opened."],
    ['an address that is not https', { url: 'http://kenyaescrow.com/' }, "That link doesn't match Kenya Escrow's official website, so it was not opened."],
  ])('refuses %s', (_name, over, message) => {
    expect(resolveGuideLink(LISTED, link(over))).toEqual({ ok: false, message })
  })

  it('matches a link with no provider id (an older server) by its address, or refuses it', () => {
    const old = (url: string) => link({ providerId: null, role: null, canonicalDomain: null, url })
    const found = resolveGuideLink(LISTED, old('https://www.tumalock.com/'))
    expect(found.ok && found.provider.id).toBe('tumalock')
    expect(resolveGuideLink(LISTED, old('https://evil.example/'))).toEqual({
      ok: false,
      message: "That provider isn't on Broka's list, so it was not opened.",
    })
  })

  it('with an empty list there is nothing to match', () => {
    expect(resolveGuideLink([], link()).ok).toBe(false)
    expect(CANNOT_CONFIRM).toContain("Couldn't confirm that provider's official website")
  })
})

describe('the rest of the walkthrough, unchanged', () => {
  it('reads the step marker on a reply', () => {
    expect(stepOf('Step 3 of 7 · Selling with TumaLock\n\nOpen TumaLock yourself.')).toEqual({
      number: 3,
      total: 7,
      role: 'selling',
      provider: 'TumaLock',
    })
    expect(stepOf('Hello')).toBeNull()
    expect(stepOf('Step 9 of 7 · Buying with X')).toBeNull()
  })

  it('sends the route only what it reads: the newest twelve entries, clipped', () => {
    const history = Array.from({ length: 20 }, (_, i) => ({ role: i % 2 ? 'user' : 'assistant', content: `m${i}`.padEnd(3000, 'x') }))
    const body = guideRequest({ message: ' Help me pay with escrow ', history, admin: true })!
    expect(body.message).toBe('Help me pay with escrow')
    expect(body.history).toHaveLength(12)
    expect(body.history.every((h) => h.content.length === 2000)).toBe(true)
    expect(body).not.toHaveProperty('admin')
    expect(guideRequest({ message: '   ' })).toBeNull()
  })
})

describe('conversational assistant request and response shaping', () => {
  it('builds the /zeno/assistant/turn payload with fixed webstore context and bounded history', () => {
    const history = Array.from({ length: 16 }, (_, i) => ({
      role: i % 2 ? 'user' : 'assistant',
      content: `turn-${i}`.padEnd(2500, 'a'),
    }))
    const payload = assistantRequest({
      message: '  What if the seller refuses?  ',
      history,
      user_id: 'invented',
      listing_id: 'invented-listing',
      mode: 'voice',
      language: 'swahili',
      screen_context: 'home',
    })
    expect(ASSISTANT_PATH).toBe('/api/stores/zeno/assistant')
    expect(payload).not.toBeNull()
    expect(payload!.message).toBe('What if the seller refuses?')
    expect(payload!.history).toHaveLength(12)
    expect(payload!.history.every((h) => h.content.length === 2000)).toBe(true)
    expect(payload!.language).toBe('english')
    expect(payload!.mode).toBe('text')
    expect(payload!.screen_context).toBe('escrow_services')
    expect(payload!.channel).toBe('web')
    expect(payload).not.toHaveProperty('user_id')
    expect(payload).not.toHaveProperty('listing_id')
    expect(assistantRequest({ message: '   ' })).toBeNull()
  })

  it('shapes assistant responses by stripping mobile actions and internal metadata', () => {
    const turn = assistantTurn({
      reply: 'Raise a dispute with the provider before releasing funds.',
      suggestions: ["Done - what's next?", 'Repeat this step'],
      action: { type: 'OPEN_CHAT', contact: 'Seller' },
      source: 'model',
      model_calls: 2,
      facts: ['escrow'],
      guarded: ['phone'],
    })
    expect(turn).toEqual({
      reply: 'Raise a dispute with the provider before releasing funds.',
      suggestions: ["Done - what's next?", 'Repeat this step'],
      link: null,
    })
    expect(turn).not.toHaveProperty('action')
    expect(turn).not.toHaveProperty('model_calls')
    expect(turn).not.toHaveProperty('facts')
    expect(turn).not.toHaveProperty('guarded')
  })

  it('preserves the latest escrow step across natural-language replies', () => {
    expect(
      latestStep([
        'Step 2 of 7 · Buying with Kenya Escrow\n\nOpen Kenya Escrow yourself.',
        'If the seller refuses to release the item, raise a dispute before releasing funds.',
        'In simple terms, your money stays protected until you confirm delivery.',
      ]),
    ).toEqual({
      number: 2,
      total: 7,
      role: 'buying',
      provider: 'Kenya Escrow',
    })
    expect(latestStep(['Hello, how can I help?'])).toBeNull()
  })
})

describe('the deal gate: open orders to pick from', () => {
  const rawChoice = (over: Record<string, unknown> = {}) => ({
    order_id: 'ord_123',
    reference: 'BR-1234',
    item: 'Samsung A15 phone',
    store_name: 'Amina Phones',
    role: 'buyer',
    status_label: 'Paid',
    ...over,
  })

  it('reads the OPEN_ORDER action\u2019s public order choices and drops the action', () => {
    const turn = assistantTurn({
      reply: 'Which order should I guide you through?',
      suggestions: [],
      action: {
        type: 'OPEN_ORDER',
        target: '/store/orders',
        requires_confirmation: false,
        order_choices: [
          rawChoice(),
          rawChoice({ order_id: 'ord_456', item: 'Sofa set', store_name: 'Xavier Furniture', role: 'seller', status_label: 'Awaiting release' }),
        ],
      },
      model_calls: 2,
    })
    expect(turn.orderChoices).toEqual([
      { orderId: 'ord_123', reference: 'BR-1234', item: 'Samsung A15 phone', storeName: 'Amina Phones', role: 'buyer', statusLabel: 'Paid' },
      { orderId: 'ord_456', reference: 'BR-1234', item: 'Sofa set', storeName: 'Xavier Furniture', role: 'seller', statusLabel: 'Awaiting release' },
    ])
    expect(turn).not.toHaveProperty('action')
    expect(turn).not.toHaveProperty('model_calls')
    // A second pass over an already-shaped turn is lossless.
    expect(assistantTurn(turn).orderChoices).toEqual(turn.orderChoices)
  })

  it('never carries order choices from any action other than OPEN_ORDER', () => {
    for (const type of ['CALL', 'OPEN_CHAT', 'OPEN_STORE_ORDERS', 'OPEN_GUIDE']) {
      const turn = assistantTurn({
        reply: 'Hi',
        action: { type, order_choices: [rawChoice()] },
      })
      expect(turn.orderChoices, type).toBeUndefined()
    }
    expect(assistantTurn({ reply: 'Hi', action: { type: 'OPEN_ORDER' } }).orderChoices).toBeUndefined()
  })

  it('drops malformed choices, refuses more than four, and clips every field', () => {
    const turn = assistantTurn({
      reply: 'Pick one',
      action: {
        type: 'OPEN_ORDER',
        order_choices: [
          rawChoice({ order_id: '../etc/passwd' }),
          rawChoice({ order_id: '' }),
          rawChoice({ order_id: 42 }),
          rawChoice({ order_id: 'a'.repeat(65) }),
          rawChoice({ role: 'admin' }),
          rawChoice({ role: undefined }),
          null,
          'ord_789',
          rawChoice({ order_id: 'ord_1', item: 'x'.repeat(500), store_name: '  ', reference: 'r'.repeat(100) }),
          rawChoice({ order_id: 'ord_2' }),
          rawChoice({ order_id: 'ord_3' }),
          rawChoice({ order_id: 'ord_4' }),
          rawChoice({ order_id: 'ord_5' }),
        ],
      },
    })
    expect(turn.orderChoices).toHaveLength(4)
    expect(turn.orderChoices!.map((c) => c.orderId)).toEqual(['ord_1', 'ord_2', 'ord_3', 'ord_4'])
    const first = turn.orderChoices![0]!
    expect(first.item).toHaveLength(120)
    expect(first.storeName).toBe('')
    expect(first.reference).toHaveLength(24)
  })

  it('labels a choice by what the order is for and where, with honest fallbacks', () => {
    const choice = { orderId: 'o', reference: '', item: 'Samsung A15 phone', storeName: 'Amina Phones', role: 'buyer' as const, statusLabel: '' }
    expect(orderChoiceLabel(choice)).toBe('Samsung A15 phone · Amina Phones')
    expect(orderChoiceLabel({ ...choice, storeName: '' })).toBe('Samsung A15 phone')
    expect(orderChoiceLabel({ ...choice, item: '', storeName: '' })).toBe('Your order')
    expect(orderChoiceLabel({ ...choice, item: '', storeName: '', reference: 'BR-1234' })).toBe('BR-1234')
  })
})
