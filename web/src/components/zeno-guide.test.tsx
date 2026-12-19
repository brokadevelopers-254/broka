// Conversational Zeno on the website (ZenoGuide.tsx):
// Verifies authenticated AI assistant integration, history forwarding,
// natural-language follow-ups during an escrow walkthrough, persistent step
// progress, stripping of mobile-only actions, honest 401 handling, and that
// the anonymous guest guide is only available as an explicitly labeled option.
import { fireEvent, render, screen, waitFor, within } from '@testing-library/react'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'

import { resetSession } from '@/lib/session-client'
import { json, stubFetch } from '@/test/fixtures'

import { ZenoGuide } from './ZenoGuide'

const SESSION = '/api/stores/session'
const ASSISTANT = '/api/stores/zeno/assistant'
const GUEST = '/api/stores/zeno/escrow'

const signedInSession = () => json({ signed_in: true, user: { id: 'u1', name: 'Amina', phone: '+254712345678' } })
const signedOutSession = () => json({ signed_in: false })

function typeAndSend(text: string) {
  const input = screen.getByPlaceholderText(/Ask Zeno anything about escrow|Type a step/)
  fireEvent.change(input, { target: { value: text } })
  fireEvent.submit(input.closest('form')!)
}

beforeEach(() => {
  resetSession()
})

afterEach(() => {
  vi.unstubAllGlobals()
  resetSession()
})

describe('ZenoGuide conversational AI integration', () => {
  it('starts an escrow conversation on /api/stores/zeno/assistant for signed-in visitors and forwards history', async () => {
    const stub = stubFetch({
      [SESSION]: signedInSession(),
      [ASSISTANT]: (call) => {
        const body = call.body as { message: string; history: { role: string; content: string }[] }
        if (body.message === 'Help me pay with escrow') {
          return json({
            reply: 'Step 1 of 7 · Buying with Kenya Escrow\n\nAgree on the item and price first.',
            suggestions: ["I'm buying", "I'm selling"],
          })
        }
        if (body.message === "I'm buying") {
          return json({
            reply: 'Step 2 of 7 · Buying with Kenya Escrow\n\nCreate the transaction on Kenya Escrow.',
            suggestions: ['Next', 'Back'],
          })
        }
        if (body.message === 'What if the seller refuses to release the item?') {
          return json({
            reply: 'Raise a dispute inside Kenya Escrow before releasing the funds. Do not confirm delivery until you inspect the item.',
            suggestions: ["Done - what's next?", 'Repeat this step'],
            action: { type: 'CALL', contact: 'Seller' },
          })
        }
        if (body.message === "I didn't understand.") {
          return json({
            reply: 'Simply put, your money stays with Kenya Escrow until you check the item and approve release.',
            suggestions: ["Done - what's next?", 'Repeat this step'],
          })
        }
        return json({
          reply: 'Step 3 of 7 · Buying with Kenya Escrow\n\nWait for the seller to accept the terms.',
          suggestions: ['Next', 'Back'],
        })
      },
    })

    render(<ZenoGuide />)
    fireEvent.click(screen.getByRole('button', { name: 'Let Zeno guide me, step by step' }))

    // Step 1 arrives from ASSISTANT, not GUEST.
    await screen.findByText(/Agree on the item and price first/)
    expect(stub.to(GUEST)).toHaveLength(0)
    expect(screen.getByTestId('zeno-guide').getAttribute('data-mode')).toBe('assistant')
    expect(screen.getByTestId('zeno-guide-step').textContent).toContain('Step 1 of 7')

    // Tap suggestion "I'm buying".
    fireEvent.click(screen.getByRole('button', { name: "I'm buying" }))
    await screen.findByText(/Create the transaction on Kenya Escrow/)
    expect(screen.getByTestId('zeno-guide-step').textContent).toContain('Step 2 of 7')

    // Ask a free-form question mid-walkthrough.
    typeAndSend('What if the seller refuses to release the item?')
    await screen.findByText(/Raise a dispute inside Kenya Escrow/)

    // Step progress indicator stays visible across the natural-language answer.
    expect(screen.getByTestId('zeno-guide-step').textContent).toContain('Step 2 of 7')

    // App-only action (CALL) is never executed or surfaced.
    expect(screen.queryByText(/Calling Seller/i)).toBeNull()

    // Ask "I didn't understand." and verify the AI answer renders (not off_script).
    typeAndSend("I didn't understand.")
    await screen.findByText(/Simply put, your money stays with Kenya Escrow/)
    expect(screen.queryByText(/off_script/i)).toBeNull()

    // Follow up to continue the walkthrough.
    typeAndSend("Okay, let's continue.")
    await screen.findByText(/Wait for the seller to accept the terms/)
    expect(screen.getByTestId('zeno-guide-step').textContent).toContain('Step 3 of 7')

    // Verify history was forwarded on each call to /api/stores/zeno/assistant.
    const calls = stub.to(ASSISTANT)
    expect(calls).toHaveLength(5)
    expect((calls[0]!.body as { history: unknown[] }).history).toEqual([])
    expect((calls[2]!.body as { history: { role: string; content: string }[] }).history).toHaveLength(4)
    expect((calls[3]!.body as { history: { role: string; content: string }[] }).history).toHaveLength(6)
    expect(stub.to(GUEST)).toHaveLength(0)
  })

  it('handles 401 authentication failure honestly and never silently falls back to the guest guide', async () => {
    const stub = stubFetch({
      [SESSION]: signedInSession(),
      [ASSISTANT]: json({ error: { code: 'SIGNED_OUT', message: 'Sign in to continue.' } }, 401),
    })

    render(<ZenoGuide />)
    fireEvent.click(screen.getByRole('button', { name: 'Let Zeno guide me, step by step' }))

    const alert = await screen.findByTestId('zeno-auth-required')
    expect(alert.textContent).toContain('Sign in to continue.')
    expect(within(alert).getByTestId('sign-in')).toBeTruthy()
    expect(within(alert).getByTestId('zeno-guest-guide-button')).toBeTruthy()
    // Never silently fell back to /api/stores/zeno/escrow.
    expect(stub.to(GUEST)).toHaveLength(0)
  })

  it('shows sign-in to anonymous visitors and only uses the guest guide when explicitly chosen', async () => {
    const stub = stubFetch({
      [SESSION]: signedOutSession(),
      [GUEST]: json({
        reply: 'Step 1 of 7 · Buying with Kenya Escrow\n\nAgree on the terms.',
        suggestions: ['Next'],
      }),
    })

    render(<ZenoGuide />)
    fireEvent.click(screen.getByRole('button', { name: 'Let Zeno guide me, step by step' }))

    const gate = await screen.findByTestId('zeno-auth-gate')
    expect(within(gate).getByTestId('sign-in')).toBeTruthy()
    expect(stub.to(ASSISTANT)).toHaveLength(0)
    expect(stub.to(GUEST)).toHaveLength(0)

    // Visitor explicitly chooses the basic guest guide.
    fireEvent.click(screen.getByTestId('zeno-guest-guide-button'))
    await screen.findByText(/Agree on the terms/)

    expect(screen.getByTestId('zeno-guide').getAttribute('data-mode')).toBe('guest')
    expect(screen.getByTestId('zeno-guest-banner').textContent).toContain('Basic guest guide')
    expect(screen.getByText(/Basic guest guide · no AI/i)).toBeTruthy()
    expect(stub.to(GUEST)).toHaveLength(1)
    expect(stub.to(ASSISTANT)).toHaveLength(0)
  })

  it('uses a conversational placeholder in AI mode and does not fall back on server errors', async () => {
    const stub = stubFetch({
      [SESSION]: signedInSession(),
      [ASSISTANT]: json({ error: { code: 'HTTP_503', message: "Couldn't reach Zeno right now." } }, 503),
    })

    render(<ZenoGuide />)
    fireEvent.click(screen.getByRole('button', { name: 'Let Zeno guide me, step by step' }))

    await waitFor(() => expect(screen.getByText("Couldn't reach Zeno right now.")).toBeTruthy())
    expect(screen.getByPlaceholderText('Ask Zeno anything about escrow…')).toBeTruthy()
    expect(stub.to(GUEST)).toHaveLength(0)
  })
})
