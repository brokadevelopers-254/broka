// lib/transaction-prep.ts: what a person prepares about the other party before a
// provider's own site opens, and the rules each provider sets. The same rules as
// the app's (flutter_app/test/transaction_preparation_test.dart), so a person is
// told the same on either.
import { describe, expect, it } from 'vitest'

import { type SetupRequirements, UNDOCUMENTED_SETUP } from './escrow-providers'
import {
  checkDetails,
  copyAllText,
  countryByDialCode,
  DEFAULT_COUNTRY,
  emailProblem,
  isEmptyDetails,
  nameProblem,
  otherParty,
  parsePhone,
  parseRole,
  PHONE_COUNTRIES,
  registrationSummary,
  REQUIREMENT_LABEL,
  requestMessage,
  roleChoiceLabel,
  tidyName,
} from './transaction-prep'

const setup = (over: Partial<SetupRequirements> = {}): SetupRequirements => ({ ...UNDOCUMENTED_SETUP, ...over })

// What each listed provider says it needs, as the backend's seed records it.
const KENYA_ESCROW = setup({ fullName: 'not_required', phone: 'required', email: 'not_required', buyerNeedsAccount: false, sellerNeedsAccount: false })
const KELELE = setup({ fullName: 'optional', phone: 'optional', email: 'optional', buyerNeedsAccount: null, sellerNeedsAccount: false })
const AMINITRUST = setup({ fullName: 'unknown', phone: 'optional', email: 'optional', buyerNeedsAccount: true, sellerNeedsAccount: true })
const TUMALOCK = setup({ fullName: 'required', phone: 'required', email: 'required', buyerNeedsAccount: true, sellerNeedsAccount: true })

describe('the four words a provider can use, and the one it cannot soften', () => {
  it('are labelled for the person, and "unknown" is never "optional" or "not needed"', () => {
    expect(REQUIREMENT_LABEL).toEqual({
      required: 'Required',
      optional: 'Optional',
      not_required: 'Not needed',
      unknown: 'Not documented',
    })
  })
})

describe('which side of the deal', () => {
  it('reads buying and selling from a Zeno link, and nothing else', () => {
    expect(parseRole('buying')).toBe('buying')
    expect(parseRole('selling')).toBe('selling')
    for (const odd of ['buyer', 'Buying', '', null, undefined, 5, true, []]) expect(parseRole(odd)).toBeNull()
  })

  it('the other party is the other side', () => {
    expect(otherParty('buying')).toBe('seller')
    expect(otherParty('selling')).toBe('buyer')
    expect(roleChoiceLabel('buying')).toBe("I'm buying")
    expect(roleChoiceLabel('selling')).toBe("I'm selling")
  })
})

describe('phone numbers', () => {
  it.each([
    '0712 345 678',
    '0712345678',
    '712345678',
    '254712345678',
    '+254 712 345 678',
    '+254712345678',
    '00254712345678',
    '+254 0712 345 678',
    '(0712) 345-678',
    '0712.345.678',
  ])('every way a Kenyan number is written means the same number: %s', (raw) => {
    const { phone, problem } = parsePhone(raw)
    expect(problem).toBeNull()
    expect(phone).toEqual({ e164: '+254712345678', display: '+254 712 345 678', copy: '0712345678' })
  })

  it('Kenya is the default country, and its 01 numbers are accepted too', () => {
    expect(DEFAULT_COUNTRY.dialCode).toBe('+254')
    expect(PHONE_COUNTRIES[0]).toBe(DEFAULT_COUNTRY)
    expect(parsePhone('0112 345 678').phone?.e164).toBe('+254112345678')
  })

  it('a number of another country keeps its own code and copies in full', () => {
    expect(parsePhone('+256 712 345 678').phone).toEqual({ e164: '+256712345678', display: '+256 712 345 678', copy: '+256712345678' })
    // The country chosen beside the field completes a number typed without a code.
    expect(parsePhone('0712 345 678', countryByDialCode('+256')).phone?.e164).toBe('+256712345678')
    // A country this page does not know is checked by length only.
    expect(parsePhone('+44 20 7946 0958').phone?.e164).toBe('+442079460958')
  })

  it('a wrong number is refused with a reason, never accepted and never silently fixed', () => {
    expect(parsePhone('12345').problem).toContain('too short')
    expect(parsePhone('0712 345 6789').problem).toContain('too long')
    expect(parsePhone('0212 345 678').problem).toBe('A Kenyan mobile number starts with 07 or 01.')
    expect(parsePhone('0712-ABC-678').problem).toBe('Use digits only, for example 0712 345 678.')
    expect(parsePhone('+0044 123').problem).toContain('does not look right')
    for (const bad of ['12345', '0712 345 6789', '0212 345 678', 'abc']) expect(parsePhone(bad).phone).toBeNull()
  })

  it('an empty field is neither a number nor an error: whether it matters is the provider\u2019s call', () => {
    expect(parsePhone('')).toEqual({ phone: null, problem: null })
    expect(parsePhone('   ')).toEqual({ phone: null, problem: null })
  })
})

describe('email and name', () => {
  it('emails are well formed or refused; empty is left to the provider', () => {
    for (const ok of ['jane@example.com', 'jane.w+escrow@mail.co.ke', ' a_b@c-d.org ']) expect(emailProblem(ok)).toBeNull()
    for (const bad of ['jane', 'jane@', '@example.com', 'jane@example', 'jane@@example.com', 'ja ne@example.com', 'jane@example..com', `${'x'.repeat(300)}@example.com`]) {
      expect(emailProblem(bad), bad).toBe('Enter a valid email address, like name@example.com.')
    }
    expect(emailProblem('')).toBeNull()
  })

  it('names are tidied, and must have letters - not an email or a number', () => {
    expect(tidyName('  Jane \t  Wanjiku\n')).toBe('Jane Wanjiku')
    expect(nameProblem('Jane Wanjiku')).toBeNull()
    expect(nameProblem('Wanjiku wa Kamau-Òdéró')).toBeNull()
    expect(nameProblem('')).toBeNull()
    expect(nameProblem('J')).toBe('Enter their full name.')
    expect(nameProblem('x'.repeat(81))).toBe('That name is too long.')
    expect(nameProblem('jane@example.com')).toBe('Enter their name, with letters.')
    expect(nameProblem('0712345678')).toBe('Enter their name, with letters.')
  })
})

describe('checking the details against what the provider needs', () => {
  const check = (s: SetupRequirements, over: Partial<{ fullName: string; phone: string; email: string }> = {}) =>
    checkDetails({ fullName: '', phone: '', email: '', setup: s, ...over })

  it('Kenya Escrow needs only the phone: it can go ahead with nothing else', () => {
    expect(check(KENYA_ESCROW).problems).toEqual({ phone: 'Required: this provider needs the phone number.' })
    const ok = check(KENYA_ESCROW, { phone: '0712345678' })
    expect(ok.ok).toBe(true)
    expect(ok.details.phone?.copy).toBe('0712345678')
  })

  it('TumaLock needs all three, each named when missing', () => {
    expect(check(TUMALOCK).problems).toEqual({
      fullName: 'Required: this provider needs the full name.',
      phone: 'Required: this provider needs the phone number.',
      email: 'Required: this provider needs the email address.',
    })
    expect(check(TUMALOCK, { fullName: 'Jane Wanjiku', phone: '0712345678', email: 'jane@example.com' }).ok).toBe(true)
  })

  it('Kelele and AminiTrust force nothing: all may be left empty', () => {
    expect(check(KELELE).ok).toBe(true)
    expect(check(AMINITRUST).ok).toBe(true)
    expect(isEmptyDetails(check(KELELE).details)).toBe(true)
  })

  it('"Not documented" is not "required" and not "optional": nothing is forced, and nothing is claimed', () => {
    expect(check(UNDOCUMENTED_SETUP).ok).toBe(true)
    expect(REQUIREMENT_LABEL[AMINITRUST.fullName]).toBe('Not documented')
  })

  it('whatever is typed must be well formed, even where it is not required', () => {
    const r = check(KELELE, { fullName: 'J', phone: '12345', email: 'not-an-email' })
    expect(Object.keys(r.problems).sort()).toEqual(['email', 'fullName', 'phone'])
    // ...and a bad value is not carried into what would be copied.
    expect(r.details).toEqual({ fullName: '', phone: null, email: '' })
  })

  it('a different country code on the field completes a number typed without one', () => {
    const r = checkDetails({ fullName: '', phone: '0712345678', email: '', setup: KELELE, country: countryByDialCode('+250') })
    expect(r.details.phone?.e164).toBe('+250712345678')
  })
})

describe('what is copied', () => {
  it('"copy all" is the entered details, labelled - and only those', () => {
    const r = checkDetails({ fullName: ' Jane  Wanjiku ', phone: '+254 712 345 678', email: ' jane@example.com ', setup: TUMALOCK })
    expect(copyAllText(r.details)).toBe('Full name: Jane Wanjiku\nPhone: 0712345678\nEmail: jane@example.com')
    expect(copyAllText(check2({ phone: '0712345678' }))).toBe('Phone: 0712345678')
    expect(copyAllText(check2({}))).toBe('')
  })

  function check2(over: Partial<{ fullName: string; phone: string; email: string }>) {
    return checkDetails({ fullName: '', phone: '', email: '', setup: KELELE, ...over }).details
  }
})

describe('the message that asks the other person', () => {
  it('always asks for a name and a phone, and for an email only where the provider requires one', () => {
    const plain = requestMessage({ providerName: 'Kenya Escrow', setup: KENYA_ESCROW })
    expect(plain).toContain('• Your full name')
    expect(plain).toContain('• Your phone number')
    expect(plain).not.toContain('email')
    expect(requestMessage({ providerName: 'TumaLock', setup: TUMALOCK })).toContain('• Your email address')
    expect(requestMessage({ providerName: 'Kelele', setup: KELELE })).not.toContain('email')
  })

  it('names the provider, carries no link, and says never to send a PIN, an OTP or a payment link', () => {
    const m = requestMessage({ providerName: 'AminiTrust', setup: AMINITRUST })
    expect(m).toContain('AminiTrust')
    expect(m).not.toMatch(/https?:|www\.|\.com|\.co\.ke/i)
    expect(m).toContain("Please don't send any PIN, OTP, password or payment link.")
  })
})

describe('accounts', () => {
  it('say what is documented and call a gap a gap', () => {
    expect(registrationSummary(KENYA_ESCROW, false)).toBe('No account needed')
    expect(registrationSummary(KENYA_ESCROW)).toBe('No account needed')
    expect(registrationSummary(TUMALOCK, true)).toBe('Account needed for both the buyer and the seller')
    expect(registrationSummary(AMINITRUST)).toBe('Account needed for both the buyer and the seller')
    expect(registrationSummary(KELELE)).toBe("The seller doesn't need an account; whether the buyer does is not documented")
    expect(registrationSummary(UNDOCUMENTED_SETUP)).toBe('Not documented')
    expect(registrationSummary(UNDOCUMENTED_SETUP, true)).toBe('An account is needed')
    expect(registrationSummary(setup({ buyerNeedsAccount: true }))).toBe(
      'The buyer needs an account; whether the seller does is not documented',
    )
    expect(registrationSummary(setup({ buyerNeedsAccount: true, sellerNeedsAccount: false }))).toBe(
      'The buyer needs an account; the seller does not',
    )
    expect(registrationSummary(setup({ sellerNeedsAccount: true, buyerNeedsAccount: false }))).toBe(
      'The seller needs an account; the buyer does not',
    )
    expect(registrationSummary(setup({ buyerNeedsAccount: false }))).toBe(
      "The buyer doesn't need an account; whether the seller does is not documented",
    )
  })
})
