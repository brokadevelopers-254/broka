// What a person prepares about the OTHER party before opening an escrow
// provider's own website: their name, phone and email - and the rules for what
// each provider needs of them. The same rules as the app's
// (flutter_app/lib/features/safe_payment/counterparty_details.dart), so a
// person is told the same thing on either.
//
// This file has no browser and no React in it, so every rule is tested
// directly (transaction-prep.test.ts).
//
// WHAT THIS IS NOT. BROKA does not move, hold or release anyone's money, and
// it never talks to the other person for you. Nothing here is sent to BROKA,
// saved or logged: the details live in the window that collected them
// (components/TransactionPrep.tsx) and reach the clipboard or the share sheet
// only when the person presses a button. BROKA does not look anyone up either:
// the person types the details, picks them from their own contacts, or asks.
//
// REQUIREMENTS ARE THE PROVIDER'S, AND MAY BE UNKNOWN. "Unknown" is shown as
// "Not documented" and is never treated as "optional" or "not needed".
import type { FieldRequirement, SetupRequirements } from './escrow-providers'

/** Which side of the deal the person is on. */
export type TransactionRole = 'buying' | 'selling'

/** The role a Zeno link names; null for anything else (an older server sends none). */
export function parseRole(value: unknown): TransactionRole | null {
  return value === 'buying' || value === 'selling' ? value : null
}

/** The person whose details are being prepared. */
export const otherParty = (role: TransactionRole): 'seller' | 'buyer' => (role === 'buying' ? 'seller' : 'buyer')

export const roleChoiceLabel = (role: TransactionRole): string => (role === 'buying' ? "I'm buying" : "I'm selling")

export const ROLES: readonly TransactionRole[] = ['buying', 'selling']

/** One detail about the other party. */
export type CounterpartyField = 'fullName' | 'phone' | 'email'

export const FIELD_LABEL: Record<CounterpartyField, string> = {
  fullName: 'Full name',
  phone: 'Phone number',
  email: 'Email address',
}

/** What the page shows beside a field. */
export const REQUIREMENT_LABEL: Record<FieldRequirement, string> = {
  required: 'Required',
  optional: 'Optional',
  not_required: 'Not needed',
  unknown: 'Not documented',
}

export const requirementFor = (setup: SetupRequirements, field: CounterpartyField): FieldRequirement => setup[field]

/**
 * "No account needed", "Account needed for both the buyer and the seller", and
 * so on, or "Not documented". [registrationRequired] is the record's own
 * conditions.registration_required when the caller has it; it decides first.
 */
export function registrationSummary(setup: SetupRequirements, registrationRequired: boolean | null = null): string {
  const buyer = setup.buyerNeedsAccount
  const seller = setup.sellerNeedsAccount
  if (registrationRequired === false || (buyer === false && seller === false)) return 'No account needed'
  if (buyer === true && seller === true) return 'Account needed for both the buyer and the seller'
  if (buyer === true) {
    return seller === false
      ? 'The buyer needs an account; the seller does not'
      : 'The buyer needs an account; whether the seller does is not documented'
  }
  if (seller === true) {
    return buyer === false
      ? 'The seller needs an account; the buyer does not'
      : 'The seller needs an account; whether the buyer does is not documented'
  }
  if (seller === false) return "The seller doesn't need an account; whether the buyer does is not documented"
  if (buyer === false) return "The buyer doesn't need an account; whether the seller does is not documented"
  if (registrationRequired === true) return 'An account is needed'
  return 'Not documented'
}

// ── Phone ─────────────────────────────────────────────────────────────────

/** A country whose numbers can be completed from a national number. */
export interface PhoneCountry {
  name: string
  /** With the plus: "+254". */
  dialCode: string
  /** How many digits follow the code once the trunk "0" is dropped. */
  nationalDigits: number
}

/** The markets BROKA's providers serve. Kenya is the default. */
export const PHONE_COUNTRIES: readonly PhoneCountry[] = [
  { name: 'Kenya', dialCode: '+254', nationalDigits: 9 },
  { name: 'Uganda', dialCode: '+256', nationalDigits: 9 },
  { name: 'Tanzania', dialCode: '+255', nationalDigits: 9 },
  { name: 'Rwanda', dialCode: '+250', nationalDigits: 9 },
]

export const DEFAULT_COUNTRY: PhoneCountry = PHONE_COUNTRIES[0]!

/** The country with [dialCode], or Kenya. */
export const countryByDialCode = (dialCode: string): PhoneCountry =>
  PHONE_COUNTRIES.find((c) => c.dialCode === dialCode) ?? DEFAULT_COUNTRY

const codeDigits = (c: PhoneCountry) => c.dialCode.slice(1)

/** A phone number that was accepted. */
export interface ParsedPhone {
  /** "+254712345678". */
  e164: string
  /** "+254 712 345 678", for reading. */
  display: string
  /** What "Copy phone" puts on the clipboard: Kenyan numbers in the local form the providers' own forms ask for ("0712345678"), everything else in full. */
  copy: string
}

/**
 * [raw] as a phone number, or why not. An empty field is neither: whether
 * that matters is the provider's requirement, not this function's.
 *
 * Accepts the ways people write a Kenyan number - 0712 345 678, 712345678,
 * 254712345678, +254 712 345 678, 00254712345678, even +254 0712345678 - and a
 * number of any other country with its code. A Kenyan number must be a mobile
 * one (07.. or 01..); the others only need the right length.
 */
export function parsePhone(
  raw: string,
  country: PhoneCountry = DEFAULT_COUNTRY,
): { phone: ParsedPhone | null; problem: string | null } {
  const text = raw.trim()
  if (!text) return { phone: null, problem: null }
  if (!/^\+?[0-9 ()\-.]+$/.test(text)) return { phone: null, problem: 'Use digits only, for example 0712 345 678.' }
  let digits = text.replace(/[^0-9]/g, '')
  const international = text.startsWith('+') || digits.startsWith('00')
  if (digits.startsWith('00')) digits = digits.slice(2)

  let known: PhoneCountry
  let national: string
  if (international) {
    const found = PHONE_COUNTRIES.find((c) => digits.startsWith(codeDigits(c)))
    if (!found) {
      // A country this page does not know: only its length can be checked.
      if (digits.length < 8 || digits.length > 15 || digits.startsWith('0')) {
        return { phone: null, problem: 'That number does not look right. Check the country code and the digits.' }
      }
      return { phone: { e164: `+${digits}`, display: `+${digits}`, copy: `+${digits}` }, problem: null }
    }
    known = found
    national = digits.slice(codeDigits(found).length)
  } else if (digits.startsWith('0')) {
    known = country
    national = digits.slice(1)
  } else if (digits.startsWith(codeDigits(country)) && digits.length === codeDigits(country).length + country.nationalDigits) {
    known = country
    national = digits.slice(codeDigits(country).length)
  } else {
    known = country
    national = digits
  }

  // "+254 0712 345 678": the trunk zero typed after the code.
  if (national.startsWith('0') && national.length === known.nationalDigits + 1) national = national.slice(1)

  if (national.length < known.nationalDigits) {
    return {
      phone: null,
      problem: `That number is too short. A ${known.name} number has ${known.nationalDigits} digits after ${known.dialCode}.`,
    }
  }
  if (national.length > known.nationalDigits) {
    return {
      phone: null,
      problem: `That number is too long. A ${known.name} number has ${known.nationalDigits} digits after ${known.dialCode}.`,
    }
  }
  if (known.dialCode === '+254' && !(national.startsWith('7') || national.startsWith('1'))) {
    return { phone: null, problem: 'A Kenyan mobile number starts with 07 or 01.' }
  }
  const spaced = `${national.slice(0, 3)} ${national.slice(3, 6)} ${national.slice(6)}`
  const e164 = `${known.dialCode}${national}`
  return {
    phone: { e164, display: `${known.dialCode} ${spaced}`, copy: known.dialCode === '+254' ? `0${national}` : e164 },
    problem: null,
  }
}

// ── Email and name ────────────────────────────────────────────────────────

// The same shape the backend accepts for a provider's own contact address.
const EMAIL = /^[A-Za-z0-9._%+-]{1,64}@[A-Za-z0-9.-]{1,190}\.[A-Za-z]{2,24}$/
const CONTROL = /[\u0000-\u001f\u007f]/g

/** Why [raw] is not an email address, or null (also for an empty field). */
export function emailProblem(raw: string): string | null {
  const text = raw.trim()
  if (!text) return null
  if (text.length > 254 || text.includes('..') || !EMAIL.test(text)) return 'Enter a valid email address, like name@example.com.'
  return null
}

/** [raw] with its spaces tidied: no runs, none at the ends. */
export const tidyName = (raw: string): string => raw.replace(CONTROL, ' ').trim().replace(/\s+/g, ' ')

/** Why [raw] is not a usable name, or null (also for an empty field). */
export function nameProblem(raw: string): string | null {
  const text = tidyName(raw)
  if (!text) return null
  if ([...text].length < 2) return 'Enter their full name.'
  if ([...text].length > 80) return 'That name is too long.'
  if (text.includes('@') || !/\p{L}/u.test(text)) return 'Enter their name, with letters.'
  return null
}

// ── Checking all three against a provider ─────────────────────────────────

/** The details once they have passed [checkDetails]: tidied, with the phone in every form needed. */
export interface PreparedDetails {
  fullName: string
  phone: ParsedPhone | null
  email: string
}

export const NO_DETAILS: PreparedDetails = { fullName: '', phone: null, email: '' }

export const isEmptyDetails = (d: PreparedDetails): boolean => !d.fullName && !d.phone && !d.email

/** The lines of "Copy all details": only what was entered, labelled. */
export function copyAllText(d: PreparedDetails): string {
  return [
    d.fullName ? `Full name: ${d.fullName}` : null,
    d.phone ? `Phone: ${d.phone.copy}` : null,
    d.email ? `Email: ${d.email}` : null,
  ]
    .filter((line): line is string => line !== null)
    .join('\n')
}

export type DetailProblems = Partial<Record<CounterpartyField, string>>

export interface DetailsCheck {
  /** A message per field that is missing or wrong. Empty when the details can go ahead. */
  problems: DetailProblems
  details: PreparedDetails
  ok: boolean
}

/**
 * Checks what was typed against what [setup] says the provider needs.
 *
 * A REQUIRED field that is empty is a problem. A field the provider does not
 * require, or has not documented, may be left empty; but whatever IS typed
 * must be well formed, required or not: "not an email" is wrong anywhere.
 */
export function checkDetails(input: {
  fullName: string
  phone: string
  email: string
  setup: SetupRequirements
  country?: PhoneCountry
}): DetailsCheck {
  const { setup } = input
  const problems: DetailProblems = {}
  const name = tidyName(input.fullName)
  const mail = input.email.trim()
  const parsed = parsePhone(input.phone, input.country ?? DEFAULT_COUNTRY)

  const needed = (field: CounterpartyField, isEmpty: boolean) => {
    if (isEmpty && setup[field] === 'required') {
      problems[field] = `Required: this provider needs the ${FIELD_LABEL[field].toLowerCase()}.`
    }
  }
  needed('fullName', name === '')
  needed('phone', input.phone.trim() === '')
  needed('email', mail === '')

  const nameBad = nameProblem(input.fullName)
  if (nameBad) problems.fullName = nameBad
  if (parsed.problem) problems.phone = parsed.problem
  const mailBad = emailProblem(input.email)
  if (mailBad) problems.email = mailBad

  return {
    problems,
    ok: Object.keys(problems).length === 0,
    details: { fullName: nameBad ? '' : name, phone: parsed.phone, email: mailBad ? '' : mail },
  }
}

// ── What is said to the other person ──────────────────────────────────────

/**
 * The message "Request details" puts in the share sheet. BROKA never sends
 * it: the person chooses the app and the recipient and presses send
 * themselves.
 *
 * It asks for a full name and a phone number always (they are standard
 * preparation) and for an email only when the provider requires one. It says
 * nothing private about the sender, carries no link (BROKA's own advice is not
 * to trust a payment link someone sends you, so BROKA does not send one), and
 * tells the other person not to send a PIN, OTP or password.
 */
export function requestMessage(input: { providerName: string; setup: SetupRequirements }): string {
  const wants = ['Your full name', 'Your phone number', ...(input.setup.email === 'required' ? ['Your email address'] : [])]
  return (
    `Hi! I'd like us to use ${input.providerName} for this deal. To set it up I need a few details from you.\n` +
    '\n' +
    'Please reply with:\n' +
    `${wants.map((w) => `• ${w}`).join('\n')}\n` +
    '\n' +
    `Please don't send any PIN, OTP, password or payment link. I'll open ${input.providerName} myself.`
  )
}
