// Unit rules behind the unified escrow visual-guide activation:
// provider selection alone decides provider_id, visual-guide use and the
// opener; missing providers never silently become Kenya Escrow.

import { describe, expect, it } from 'vitest'

import {
  buildVisualGuideContext,
  cleanGuideContext,
  escrowGuideActivation,
  GUIDE_OPENERS,
  guideRequest,
  matchProviderChoice,
  payingWith,
  PROVIDER_SELECTION_TEXT,
} from './zeno-guide'

const OPTIONS = [
  { id: 'kenyaescrow', name: 'Kenya Escrow' },
  { id: 'tumalock', name: 'TumaLock' },
  { id: 'aminitrust', name: 'AminiTrust' },
]

describe('escrowGuideActivation', () => {
  it('establishes the provider first when none was selected (never assumes Kenya Escrow)', () => {
    const a = escrowGuideActivation({})
    expect(a).toEqual({
      providerId: null,
      providerName: '',
      usesVisualGuide: false,
      needsProviderSelection: true,
      opener: '',
    })
    expect(PROVIDER_SELECTION_TEXT).toMatch(/Which escrow service/i)
  })

  it('activates the Kenya Escrow visual guide for directory id and manifest id', () => {
    for (const id of ['kenyaescrow', 'kenya_escrow', 'KenyaEscrow']) {
      const a = escrowGuideActivation({ providerId: id, providerName: 'Kenya Escrow', prompt: payingWith('Kenya Escrow') })
      expect(a.providerId).toBe('kenya_escrow')
      expect(a.usesVisualGuide).toBe(true)
      expect(a.needsProviderSelection).toBe(false)
      expect(a.opener).toBe('Guide me through Kenya Escrow')
    }
  })

  it('activates another listed provider on its own walkthrough, not the visual engine', () => {
    const a = escrowGuideActivation({ providerId: 'tumalock', providerName: 'TumaLock' })
    expect(a.providerId).toBe('tumalock')
    expect(a.usesVisualGuide).toBe(false)
    expect(a.needsProviderSelection).toBe(false)
    expect(a.opener).toBe('Walk me through paying with TumaLock')
  })

  it('uses the seller opener for another provider when the deal role is seller', () => {
    const a = escrowGuideActivation({ providerId: 'tumalock', providerName: 'TumaLock', role: 'seller' })
    expect(a.opener).toBe('How do I get paid through TumaLock?')
  })
})

describe('matchProviderChoice', () => {
  it('matches an exact name or id, and a single provider named in a short sentence', () => {
    expect(matchProviderChoice('tumalock', OPTIONS)?.id).toBe('tumalock')
    expect(matchProviderChoice('What about TumaLock?', OPTIONS)?.id).toBe('tumalock')
  })

  it('refuses ambiguous or unmatched text rather than guessing a provider', () => {
    expect(matchProviderChoice('Kenya Escrow or TumaLock', OPTIONS)).toBeNull()
    expect(matchProviderChoice('How do escrow fees work?', OPTIONS)).toBeNull()
    expect(matchProviderChoice('', OPTIONS)).toBeNull()
  })
})

describe('guideRequest and guide_context whitelisting', () => {
  it('forwards a clean visual guide_context on the public route', () => {
    const ctx = buildVisualGuideContext({
      providerId: 'kenyaescrow',
      deal: { role: 'buyer', itemDescription: 'Samsung A15 (0712 345 678 call me)', agreedAmount: 15300, currency: 'KES' },
    })
    const req = guideRequest({ message: 'Guide me through Kenya Escrow', history: [], guide_context: ctx })
    expect(req?.guide_context?.provider_id).toBe('kenya_escrow')
    expect(JSON.stringify(req)).not.toContain('0712')
  })

  it('never attaches guide_context for a non-visual provider on the public route', () => {
    const req = guideRequest({
      message: payingWith('TumaLock'),
      history: [],
      guide_context: { provider_id: 'tumalock', visual_guide: true, active: true },
    })
    expect(req).toEqual({ message: payingWith('TumaLock'), history: [] })
    expect(cleanGuideContext({ provider_id: 'tumalock', visual_guide: true })).toBeNull()
  })

  it('keeps guide_context optional so plain text walkthrough turns are unchanged', () => {
    const req = guideRequest({ message: GUIDE_OPENERS.buying, history: [] })
    expect(req).toEqual({ message: GUIDE_OPENERS.buying, history: [] })
  })
})
