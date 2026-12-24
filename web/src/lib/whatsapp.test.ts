import { describe, expect, it } from 'vitest'

import { whatsappDigits, whatsappGreeting, whatsappUrl } from './whatsapp'

describe('WhatsApp links', () => {
  it('builds wa.me links from E.164 numbers without the +', () => {
    expect(whatsappDigits('+254712345678')).toBe('254712345678')
    expect(whatsappDigits(' +254 712 345 678 ')).toBe('254712345678')
    expect(whatsappUrl('+254712345678')).toBe('https://wa.me/254712345678')
  })

  it('prefills an encoded greeting when given', () => {
    const url = whatsappUrl('+254712345678', whatsappGreeting('Clanix & Sons', 'A15'))
    expect(url).toBe(
      `https://wa.me/254712345678?text=${encodeURIComponent('Hello Clanix & Sons, I\'m asking about "A15" on your BROKA store.')}`,
    )
    expect(whatsappGreeting('Clanix')).toContain('Hello Clanix')
  })

  it('returns null for missing or invalid numbers', () => {
    for (const bad of [undefined, null, '', '   ', '123', 'abc123456', '+2547001234567ext']) {
      expect(whatsappUrl(bad)).toBeNull()
    }
  })
})
