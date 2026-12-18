// Zeno on the website (ZenoGuide.tsx): signed-in visitors talk to BROKA's
// existing conversational assistant through its authenticated proxy, with the
// conversation history carried every turn; anonymous visitors are offered the
// fixed guest guide only as an explicit, labelled alternative; an auth failure
// shows the storefront sign-in flow and never falls back to fixed replies.
import { fireEvent, render, screen, waitFor, within } from '@testing-library/react'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'

import { resetSession } from '@/lib/session-client'
import { json, SIGNED_IN, stubFetch } from '@/test/fixtures'

import { ZenoGuide } from './ZenoGuide'

vi.mock('next/navigation', () => ({ useRouter: () => ({ push: vi.fn() }) }))

const SESSION = '/api/stores/session'
const ASSISTANT = '/api/stores/zeno/assistant'
const GUEST = '/api/stores/zeno/escrow'

type Body = { message: string; history: Array<{ role: string; content: string }> }
type Call = { body: unknown }

const bodyOf = (call: Call | undefined) => call!.body as Body

const stepOne = 'Step 1 of 7 · Buying with Kenya Escrow\n\nOpen Kenya Escrow yourself.'
const stepTwo = 'Step 2 of 7 · Buying with Kenya Escrow\n\nAgree the details.'

const stepReply = (reply: string, extra: Record<string, unknown> = {}) =>
  json({ reply, suggestions: ["Done - what's next?", 'Repeat this step'], ...extra })

const openZeno = () => {
  fireEvent.click(screen.getByRole('button', { name: 'Let Zeno guide me, step by step' }))
}

const ask = (text: string) => {
  fireEvent.change(screen.getByLabelText('Ask Zeno'), { target: { value: text } })
  fireEvent.click(screen.getByRole('button', { name: 'Send' }))
}

beforeEach(() => resetSession())
afterEach(() => resetSession())

describe('a signed-in storefront visitor', () => {
  it('starts an escrow conversation through the authenticated assistant proxy, not the fixed guide', async () => {
    const stub = stubFetch({
      [SESSION]: json(SIGNED_IN),
      [ASSISTANT]: stepReply(stepOne),
    })
    render(<ZenoGuide />)
    openZeno()
    await waitFor(() => expect(stub.to(ASSISTANT, 'POST')).toHaveLength(1))
    const sent = bodyOf(stub.to(ASSISTANT, 'POST')[0])
    expect(sent.message).toBe('Help me pay with escrow')
    expect(sent.history).toEqual([])
    expect(stub.to(GUEST)).toHaveLength(0)
    expect(screen.getByTestId('zeno-guide').getAttribute('data-mode')).toBe('assistant')
    expect(screen.getByTestId('zeno-guide-subtitle').textContent).toBe('Your BROKA assistant')
    expect(await screen.findByText('Step 1 of 7 · Buying with Kenya Escrow')).toBeTruthy()
    expect(screen.getByTestId('zeno-guide-step').textContent).toContain('Buying with Kenya Escrow')
  })

  it('sends the conversation history, shows the assistant answer to a question mid-step, and keeps the step progress', async () => {
    const stub = stubFetch({
      [SESSION]: json(SIGNED_IN),
      [ASSISTANT]: (c) => {
        const body = bodyOf(c as Call)
        if (body.message === 'Help me pay with escrow') return stepReply(stepOne)
        return stepReply('Ask the seller to agree the release conditions before you pay.', {
          suggestions: ["Done - what's next?", 'Repeat this step'],
        })
      },
    })
    render(<ZenoGuide />)
    openZeno()
    await screen.findByText('Step 1 of 7 · Buying with Kenya Escrow')

    ask('What if the seller refuses to release the item?')
    expect(await screen.findByText('Ask the seller to agree the release conditions before you pay.')).toBeTruthy()
    const calls = stub.to(ASSISTANT, 'POST')
    expect(calls).toHaveLength(2)
    expect(bodyOf(calls[1])).toEqual({
      message: 'What if the seller refuses to release the item?',
      history: [
        { role: 'user', content: 'Help me pay with escrow' },
        { role: 'assistant', content: stepOne },
      ],
    })
    // The free-form answer carries no step marker; the progress stays on step 1.
    expect(screen.getByTestId('zeno-guide-step').textContent).toContain('Step 1 of 7')
  })

  it('"I didn\'t understand" reaches the assistant, not the old fixed off-script provider list', async () => {
    const stub = stubFetch({
      [SESSION]: json(SIGNED_IN),
      [ASSISTANT]: (c) => {
        const body = bodyOf(c as Call)
        if (body.message === 'Help me pay with escrow') return stepReply(stepOne)
        return stepReply('Of course - simply put: you choose a provider, agree the deal, and pay into its escrow.', {
          suggestions: ["Done - what's next?"],
        })
      },
    })
    render(<ZenoGuide />)
    openZeno()
    await screen.findByText('Step 1 of 7 · Buying with Kenya Escrow')

    ask("I didn't understand")
    expect(
      await screen.findByText('Of course - simply put: you choose a provider, agree the deal, and pay into its escrow.'),
    ).toBeTruthy()
    expect(stub.to(ASSISTANT, 'POST')).toHaveLength(2)
    expect(stub.to(GUEST)).toHaveLength(0)
    expect(screen.queryByText(/only covers escrow/i)).toBeNull()
  })

  it('continues the existing escrow conversation after a follow-up and a suggested tap', async () => {
    const stub = stubFetch({
      [SESSION]: json(SIGNED_IN),
      [ASSISTANT]: (c) => {
        const body = bodyOf(c as Call)
        if (body.message === 'Help me pay with escrow') return stepReply(stepOne)
        if (body.message === 'Can I use another provider?') {
          return stepReply('Yes - tell me which provider and I will walk you through it.', {
            suggestions: ["Done - what's next?", 'Repeat this step'],
          })
        }
        return stepReply(stepTwo)
      },
    })
    render(<ZenoGuide />)
    openZeno()
    await screen.findByText('Step 1 of 7 · Buying with Kenya Escrow')

    ask('Can I use another provider?')
    const answer = await screen.findByText('Yes - tell me which provider and I will walk you through it.')
    expect(answer).toBeTruthy()
    fireEvent.click(within(screen.getByTestId('zeno-guide-replies')).getByRole('button', { name: "Done - what's next?" }))

    await waitFor(() => expect(stub.to(ASSISTANT, 'POST')).toHaveLength(3))
    const third = bodyOf(stub.to(ASSISTANT, 'POST')[2])
    expect(third.message).toBe("Done - what's next?")
    expect(third.history).toEqual([
      { role: 'user', content: 'Help me pay with escrow' },
      { role: 'assistant', content: stepOne },
      { role: 'user', content: 'Can I use another provider?' },
      { role: 'assistant', content: 'Yes - tell me which provider and I will walk you through it.' },
    ])
    expect(await screen.findByText('Step 2 of 7 · Buying with Kenya Escrow')).toBeTruthy()
    expect(screen.getByTestId('zeno-guide-step').textContent).toContain('Step 2 of 7')
  })

  it('never executes an app-only action from an assistant response', async () => {
    const stub = stubFetch({
      [SESSION]: json(SIGNED_IN),
      [ASSISTANT]: stepReply(stepOne, {
        action: { type: 'CALL', contact: 'x', requires_confirmation: true },
        source: 'model',
        facts: ['profile'],
        model_calls: 1,
      }),
    })
    render(<ZenoGuide />)
    openZeno()
    await screen.findByText('Step 1 of 7 · Buying with Kenya Escrow')
    // Only the session check and the one turn were requested; no call was made.
    expect(stub.calls.map((c) => c.url).sort()).toEqual([ASSISTANT, SESSION].sort())
    expect(screen.getByTestId('zeno-guide').textContent).not.toContain('Calling')
  })

  it('handles an authentication failure with the sign-in flow and never falls back to the guest guide', async () => {
    let checks = 0
    const stub = stubFetch({
      [SESSION]: () => json(++checks === 1 ? SIGNED_IN : { signed_in: false }),
      [ASSISTANT]: json({ error: { code: 'SIGNED_OUT', message: 'Sign in to continue.' } }, 401),
    })
    render(<ZenoGuide />)
    openZeno()
    expect(await screen.findByTestId('sign-in')).toBeTruthy()
    expect(screen.getByTestId('zeno-guide-gate').textContent).toContain('Your session ended')
    expect(stub.to(GUEST)).toHaveLength(0)
    expect(screen.getByTestId('zeno-guide-subtitle').textContent).toBe('Sign in to chat with Zeno')
    expect(screen.getByTestId('zeno-use-guest-guide')).toBeTruthy()
  })
})

describe('an anonymous visitor', () => {
  it('is not auto-started on the assistant; the basic guest guide is an explicit alternative', async () => {
    const stub = stubFetch({
      [SESSION]: json({ signed_in: false }),
      [GUEST]: stepReply(stepOne),
    })
    render(<ZenoGuide />)
    openZeno()

    expect(await screen.findByTestId('sign-in')).toBeTruthy()
    expect(screen.getByTestId('zeno-guide-subtitle').textContent).toBe('Sign in to chat with Zeno')
    expect(screen.getByTestId('zeno-guest-offer').textContent).toContain('does not use the AI assistant')
    // Nothing is sent until the visitor chooses the guest guide.
    await waitFor(() => expect(stub.to(SESSION)).toHaveLength(1))
    expect(stub.to(ASSISTANT)).toHaveLength(0)
    expect(stub.to(GUEST)).toHaveLength(0)

    fireEvent.click(screen.getByTestId('zeno-use-guest-guide'))
    await waitFor(() => expect(stub.to(GUEST, 'POST')).toHaveLength(1))
    expect(bodyOf(stub.to(GUEST, 'POST')[0]).message).toBe('Help me pay with escrow')
    expect(stub.to(ASSISTANT)).toHaveLength(0)
    expect(await screen.findByText('Step 1 of 7 · Buying with Kenya Escrow')).toBeTruthy()
    expect(screen.getByTestId('zeno-guide').getAttribute('data-mode')).toBe('guest')
    expect(screen.getByTestId('zeno-guide-subtitle').textContent).toBe('Basic guest guide · fixed steps')
    expect(screen.getByTestId('zeno-guest-sign-in')).toBeTruthy()
  })
})
