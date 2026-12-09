// lib/escrow-providers.ts: what the website will and will not show as an
// escrow provider. The rules are the same as the backend's
// (escrow_directory/links.py): a link is shown only when it is an https
// address on exactly the provider's own domain, because this is the list that
// tells people where to send money and a wrong link is the harm.
import { describe, expect, it } from 'vitest'

import directoryFixture from '@/test/escrow-directory.json'

import {
  directoryView,
  isOfficialUrl,
  providerFromSnapshot,
  readDirectory,
  REQUIRED_NOTICE,
  requirementOf,
  safeProviders,
  setupOf,
  siteOf,
  UNAVAILABLE,
  UNDOCUMENTED_SETUP,
} from './escrow-providers'

/** The one provider a call returned; fails the test if there is none. */
function only<T>(items: T[]): T {
  expect(items).toHaveLength(1)
  return items[0] as T
}

const provider = (over: Record<string, unknown> = {}) => ({
  id: 'kenyaescrow',
  name: 'Kenya Escrow',
  status: 'under_review',
  review_label: 'Under review: not yet verified by Broka',
  website_url: 'https://kenyaescrow.com/',
  canonical_domain: 'kenyaescrow.com',
  summaries: { fees: 'Fee depends on the amount', limits: 'KSh 50 to KSh 240,000', requirements: 'No account required.' },
  freshness: { warnings: [] },
  ...over,
})

describe('isOfficialUrl', () => {
  it.each([
    'https://kenyaescrow.com',
    'https://kenyaescrow.com/pricing?x=1',
    'https://www.kenyaescrow.com/faq',
    'https://KenyaEscrow.com:443/faq',
  ])('accepts the provider\u2019s own page: %s', (url: string) => {
    expect(isOfficialUrl(url, 'kenyaescrow.com')).toBe(true)
  })

  it.each([
    'https://kenyaescrow.com@evil.example/', // the browser goes to evil.example
    'https://user@kenyaescrow.com/', // right host, but never legitimate in a link we hand out
    'https://kenyaescrow.com.evil.example/', // ends in a name it does not own
    'https://evilkenyaescrow.com/', // contains the name
    'http://kenyaescrow.com/', // not https
    'https://kenyaescrow.com:8443/x', // odd port
    'https://xn--kenyaescrw-8cf.com/', // punycode look-alike
    'https://sub.kenyaescrow.com/', // only the apex and www
    'https://escrowkenya.com/', // the other company
    'javascript:alert(1)',
    'data:text/html,x',
    '//kenyaescrow.com/',
    'kenyaescrow.com',
    'https://kenyaescrow.com/\n',
    'https://kenya escrow.com/',
    '',
  ])('refuses a look-alike or unsafe address: %j', (url: string) => {
    expect(isOfficialUrl(url, 'kenyaescrow.com')).toBe(false)
  })

  it('refuses non-text input and a domain that is not plain', () => {
    for (const bad of [null, undefined, 5, {}, []]) expect(isOfficialUrl(bad, 'kenyaescrow.com')).toBe(false)
    for (const domain of ['www.kenyaescrow.com', 'KenyaEscrow.com', 'xn--abc.com', 'kenyaescrow', '', null, 5]) {
      expect(isOfficialUrl('https://kenyaescrow.com/', domain)).toBe(false)
    }
  })

  it('refuses an address that is far too long', () => {
    expect(isOfficialUrl(`https://kenyaescrow.com/${'a'.repeat(400)}`, 'kenyaescrow.com')).toBe(false)
  })
})

describe('safeProviders', () => {
  it('keeps a good provider, with its words ready to show', () => {
    const p = only(safeProviders({ providers: [provider()] }))
    expect(p).toMatchObject({ id: 'kenyaescrow', name: 'Kenya Escrow', url: 'https://kenyaescrow.com/' })
    expect(p.feeSummary).toBe('Fee depends on the amount')
    expect(p.summary).toBe('KSh 50 to KSh 240,000 \u00b7 No account required.')
    expect(p.warning).toBe('Under review: not yet verified by Broka')
  })

  it('drops a provider whose address is not on its own domain - it is not shown with a warning', () => {
    const bad = provider({ website_url: 'https://kenya-escrow-pay.com/' })
    expect(safeProviders({ providers: [bad] })).toEqual([])
  })

  it('drops a provider that is not listed (a stale cache, a bug)', () => {
    for (const status of ['suspended', 'rejected', 'draft', undefined]) {
      expect(safeProviders({ providers: [provider({ status })] })).toEqual([])
    }
  })

  it('drops anything malformed rather than guessing', () => {
    const response = { providers: [null, 5, 'x', {}, provider({ id: 7 }), provider({ name: '  ' }), provider({ canonical_domain: null })] }
    expect(safeProviders(response as never)).toEqual([])
    expect(safeProviders(null)).toEqual([])
    expect(safeProviders({} as never)).toEqual([])
    expect(safeProviders({ providers: 'nope' } as never)).toEqual([])
  })

  it('says which similarly named website it is not', () => {
    const p = only(safeProviders({ providers: [provider({ not_to_be_confused_with: [{ name: 'Escrow Kenya', domain: 'escrowkenya.com' }] })] }))
    expect(p.notToBeConfusedWith).toBe('Not the same company as Escrow Kenya (escrowkenya.com).')
  })

  it('carries a freshness warning, and an approved provider with none has none', () => {
    const stale = only(safeProviders({ providers: [provider({ status: 'approved', freshness: { warnings: ['Pricing is out of date.'] } })] }))
    expect(stale.warning).toBe('Pricing is out of date.')
    const fine = only(safeProviders({ providers: [provider({ status: 'approved', freshness: { warnings: [] } })] }))
    expect(fine.warning).toBeNull()
  })

  it('strips control characters and bounds the length of what it shows', () => {
    const p = only(safeProviders({ providers: [provider({ name: 'Kenya\u0000 Escrow' + 'x'.repeat(200), summaries: { fees: 'a\nb' } })] }))
    expect(p.name).not.toMatch(/\u0000/)
    expect(p.name.length).toBeLessThanOrEqual(60)
    expect(p.feeSummary).toBe('a b')
  })
})

describe('directoryView', () => {
  it('uses the notice the API sent, and always has one', () => {
    expect(directoryView({ providers: [], disclosures: { main: 'From the API.' } }).disclaimer).toBe('From the API.')
    expect(directoryView({ providers: [] }).disclaimer).toBe(REQUIRED_NOTICE)
    expect(directoryView(null).disclaimer).toBe(REQUIRED_NOTICE)
  })

  it('collects the notices about providers that are not listed', () => {
    const view = directoryView({ providers: [], notices: [{ public_notice: 'Escrow Kenya is not on Broka\u2019s list.' }, { public_notice: null }, {}] })
    expect(view.notices).toEqual(['Escrow Kenya is not on Broka\u2019s list.'])
  })

  it('UNAVAILABLE lists nobody - none is better than a stale one - and still has the notice', () => {
    expect(UNAVAILABLE.providers).toEqual([])
    expect(UNAVAILABLE.disclaimer).toBe(REQUIRED_NOTICE)
  })

  it('the required notice is the owner\u2019s wording exactly', () => {
    expect(REQUIRED_NOTICE).toBe(
      "Broka does not operate these escrow services and does not hold, receive or release your money. The services are provided independently by their respective operators. Broka does not guarantee their performance or independently control their funds. Review the provider's current fees, conditions, refund policy and dispute procedures before paying.",
    )
  })
})

// ── What each provider needs of the other party (transaction_setup) ────────

describe('requirementOf', () => {
  it('reads the three words, and anything else is "unknown" - never a softer one', () => {
    expect(requirementOf('required')).toBe('required')
    expect(requirementOf('optional')).toBe('optional')
    expect(requirementOf('not_required')).toBe('not_required')
    expect(requirementOf('unknown')).toBe('unknown')
    for (const odd of ['mandatory', 'Required', '', null, undefined, 5, true, [], {}]) expect(requirementOf(odd)).toBe('unknown')
  })
})

describe('setupOf', () => {
  it('reads the API\u2019s transaction_setup', () => {
    expect(
      setupOf({
        counterparty_fields: { full_name: 'required', phone: 'optional', email: 'not_required' },
        account_registration: { buyer: true, seller: false },
        notes: ['  A note from the provider.  ', '', 5, 'Another.'],
        verified_by_broka: true,
      }),
    ).toEqual({
      fullName: 'required',
      phone: 'optional',
      email: 'not_required',
      buyerNeedsAccount: true,
      sellerNeedsAccount: false,
      notes: ['A note from the provider.', 'Another.'],
      verifiedByBroka: true,
    })
  })

  it('is "not documented" everywhere when it is missing or malformed - never softer', () => {
    for (const bad of [undefined, null, 5, 'x', [], {}, { counterparty_fields: 'nope', account_registration: 7 }]) {
      expect(setupOf(bad)).toEqual(UNDOCUMENTED_SETUP)
    }
    expect(UNDOCUMENTED_SETUP).toMatchObject({ fullName: 'unknown', phone: 'unknown', email: 'unknown', verifiedByBroka: false })
    expect(UNDOCUMENTED_SETUP.buyerNeedsAccount).toBeNull()
    expect(UNDOCUMENTED_SETUP.sellerNeedsAccount).toBeNull()
  })

  it('verified only when the API says exactly true, and at most four short notes are kept', () => {
    expect(setupOf({ verified_by_broka: 'true' }).verifiedByBroka).toBe(false)
    expect(setupOf({ verified_by_broka: 1 }).verifiedByBroka).toBe(false)
    const notes = setupOf({ notes: Array.from({ length: 9 }, (_, i) => `note ${i}`.padEnd(500, 'x')) }).notes
    expect(notes).toHaveLength(4)
    expect(notes.every((n) => n.length <= 300)).toBe(true)
  })
})

describe('the four listed providers, from the backend\u2019s own response', () => {
  // src/test/escrow-directory.json is GET /escrow-providers as the backend sends it, generated by
  // catalogue.public_catalogue(seed.records(), ...) - not typed here, so a change in the
  // backend's shape fails these.
  const listed = safeProviders(directoryFixture as never)
  const by = (id: string) => listed.find((p) => p.id === id)!

  it('are the four BROKA lists, each on its own domain', () => {
    expect(listed.map((p) => [p.id, p.domain, p.url])).toEqual([
      ['kenyaescrow', 'kenyaescrow.com', 'https://kenyaescrow.com/'],
      ['kelele', 'kelele.co.ke', 'https://kelele.co.ke/escrow.html'],
      ['aminitrust', 'aminitrust.com', 'https://aminitrust.com/'],
      ['tumalock', 'tumalock.com', 'https://www.tumalock.com/'],
    ])
    for (const p of listed) expect(isOfficialUrl(p.url, p.domain)).toBe(true)
  })

  it('carry what each needs of the other party, as the provider documents it', () => {
    const fields = (id: string) => [by(id).setup.fullName, by(id).setup.phone, by(id).setup.email]
    expect(fields('kenyaescrow')).toEqual(['not_required', 'required', 'not_required'])
    expect(fields('kelele')).toEqual(['optional', 'optional', 'optional'])
    expect(fields('aminitrust')).toEqual(['unknown', 'optional', 'optional'])
    expect(fields('tumalock')).toEqual(['required', 'required', 'required'])
  })

  it('carry the accounts each needs, and null where that is not documented', () => {
    const accounts = (id: string) => [by(id).setup.buyerNeedsAccount, by(id).setup.sellerNeedsAccount]
    expect(accounts('kenyaescrow')).toEqual([false, false])
    expect(accounts('kelele')).toEqual([null, false])
    expect(accounts('aminitrust')).toEqual([true, true])
    expect(accounts('tumalock')).toEqual([true, true])
    expect(by('kenyaescrow').registrationRequired).toBe(false)
    expect(by('kelele').registrationRequired).toBeNull()
    expect(by('aminitrust').registrationRequired).toBe(true)
    expect(by('tumalock').registrationRequired).toBe(true)
  })

  it('are all unverified by BROKA, and say so rather than claim a review that did not happen', () => {
    for (const p of listed) {
      expect(p.setup.verifiedByBroka, p.id).toBe(false)
      expect(p.reviewLabel, p.id).toBe('Under review: not yet verified by Broka')
    }
  })

  it('never list a retired or suspended provider', () => {
    for (const gone of ['econfirm.co.ke', 'lipasafe.co.ke', 'shikilia.co.ke', 'escrowkenya.com']) {
      expect(listed.some((p) => p.domain === gone), gone).toBe(false)
    }
    for (const gone of ['econfirm', 'lipasafe', 'shikilia', 'escrowkenya']) {
      expect(listed.some((p) => p.id === gone), gone).toBe(false)
    }
  })

  it('the look-alike warning still reaches Kenya Escrow, and not the others', () => {
    expect(by('kenyaescrow').notToBeConfusedWith).toBe('Not the same company as Escrow Kenya (escrowkenya.com).')
    expect(by('tumalock').notToBeConfusedWith).toBeNull()
  })
})

describe('siteOf', () => {
  it('is the address as a person types it', () => {
    expect(siteOf('https://kenyaescrow.com/')).toBe('kenyaescrow.com')
    expect(siteOf('https://www.tumalock.com/')).toBe('tumalock.com')
    expect(siteOf('https://kelele.co.ke/escrow.html')).toBe('kelele.co.ke/escrow.html')
  })
})

describe('providerFromSnapshot', () => {
  const saved = { id: 'p1', name: 'Example Escrow', url: 'https://escrow.example.co.ke/', domain: 'escrow.example.co.ke' }

  it('makes a provider from an order\u2019s saved copy, with nothing documented about what it needs', () => {
    const p = providerFromSnapshot(saved)!
    expect(p).toMatchObject({ id: 'p1', name: 'Example Escrow', url: saved.url, domain: saved.domain, reviewLabel: '' })
    expect(p.setup).toEqual(UNDOCUMENTED_SETUP)
    expect(p.registrationRequired).toBeNull()
  })

  it('is null when the saved address is not on the saved domain, or anything is missing', () => {
    expect(providerFromSnapshot({ ...saved, url: 'https://escrow.example.co.ke.evil.test/' })).toBeNull()
    expect(providerFromSnapshot({ ...saved, url: 'http://escrow.example.co.ke/' })).toBeNull()
    expect(providerFromSnapshot({ ...saved, url: null })).toBeNull()
    expect(providerFromSnapshot({ ...saved, domain: null })).toBeNull()
    expect(providerFromSnapshot({ ...saved, name: null })).toBeNull()
    expect(providerFromSnapshot({ ...saved, name: '  ' })).toBeNull()
  })
})

describe('readDirectory', () => {
  const view = () => directoryView(directoryFixture as never)

  it('reads back what this site\u2019s own route sends, whole', () => {
    expect(readDirectory(JSON.parse(JSON.stringify(view())))).toEqual(view())
  })

  it('drops a provider whose address is not on its own domain, rather than repair it', () => {
    const data = JSON.parse(JSON.stringify(view()))
    data.providers[0].url = 'https://kenyaescrow.com.evil.example/'
    data.providers[1].domain = 'evil.example'
    const got = readDirectory(data)!
    expect(got.providers.map((p) => p.id)).toEqual(['aminitrust', 'tumalock'])
  })

  it('reads a requirement it cannot read as "not documented"', () => {
    const data = JSON.parse(JSON.stringify(view()))
    data.providers[3].setup.fullName = 'mandatory'
    data.providers[3].setup.verifiedByBroka = 'yes'
    const got = readDirectory(data)!.providers[3]!
    expect(got.setup.fullName).toBe('unknown')
    expect(got.setup.verifiedByBroka).toBe(false)
  })

  it('is null for anything that is not a directory, and always carries the required notice', () => {
    for (const bad of [null, undefined, 5, 'x', [], {}, { providers: 'nope' }]) expect(readDirectory(bad)).toBeNull()
    expect(readDirectory({ providers: [] })!.disclaimer).toBe(REQUIRED_NOTICE)
  })
})
