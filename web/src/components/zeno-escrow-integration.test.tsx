// End-to-end component integration for the eight required Stage 2 visual-guide
// regression scenarios on the web storefront (EscrowBox, OrderView, ZenoGuide,
// ZenoVisualCard, and the browser -> Next proxy bodies).

import { fireEvent, render, screen, waitFor, within } from '@testing-library/react'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'

import { type EscrowDirectory, type EscrowProvider, REQUIRED_NOTICE, UNDOCUMENTED_SETUP } from '@/lib/escrow-providers'
import { resetSession } from '@/lib/session-client'
import { json, order, SIGNED_IN, stubFetch } from '@/test/fixtures'

import { EscrowBox } from './EscrowBox'
import { OrderView } from './OrderView'

const router = vi.hoisted(() => ({ replace: vi.fn(), push: vi.fn() }))
vi.mock('next/navigation', () => ({ useRouter: () => router }))

const SESSION = '/api/stores/session'
const ASSISTANT = '/api/stores/zeno/assistant'
const GUEST = '/api/stores/zeno/escrow'

const R2_HOME = 'https://media.broka.co.ke/img/escrow_guides/01-homepage-example.webp'
const R2_PRODUCT = 'https://media.broka.co.ke/img/escrow_guides/02-product-details-airtel-router.webp'
const R2_SERVICE = 'https://media.broka.co.ke/img/escrow_guides/03-service-details-logo-design.webp'

const provider = (id: string, name: string, domain: string): EscrowProvider => ({
  id,
  name,
  url: `https://${domain}/`,
  domain,
  reviewLabel: 'Under review: not yet verified by Broka',
  feeSummary: 'Fees apply',
  summary: 'Independent service',
  warning: null,
  notToBeConfusedWith: null,
  setup: UNDOCUMENTED_SETUP,
  registrationRequired: null,
})

const DIRECTORY: EscrowDirectory = {
  providers: [
    provider('kenyaescrow', 'Kenya Escrow', 'kenyaescrow.com'),
    provider('tumalock', 'TumaLock', 'tumalock.com'),
    provider('aminitrust', 'AminiTrust', 'aminitrust.co.ke'),
  ],
  disclaimer: REQUIRED_NOTICE,
  notices: [],
}

function vgPayload(opts: {
  stage: string
  stageIndex: number
  label: string
  tx?: 'product' | 'service' | null
  assetId?: string | null
  url?: string
  text?: string
}) {
  const urls: Record<string, string> = {
    ke_homepage: R2_HOME,
    ke_product_details: R2_PRODUCT,
    ke_service_details: R2_SERVICE,
  }
  const assetId = opts.assetId
  return {
    reply: `Kenya Escrow guide · ${opts.label}\n\n${opts.text ?? 'Look at the reference screen.'}`,
    suggestions: ['What exactly is Kenya Escrow?'],
    action: null,
    source: 'rules',
    visual_guide: {
      provider_id: 'kenya_escrow',
      provider_name: 'Kenya Escrow',
      website: 'https://kenyaescrow.com',
      stage: opts.stage,
      stage_index: opts.stageIndex,
      stage_count: 4,
      stage_label: opts.label,
      transaction_type: opts.tx ?? null,
      controls: [
        ...(opts.stageIndex > 0 ? [{ id: 'back', label: 'Back', message: 'Back' }] : []),
        ...(opts.stageIndex < 3 ? [{ id: 'continue', label: 'Continue', message: 'Continue' }] : []),
        { id: 'sees_screen', label: 'I can see this screen', message: 'I can see this screen' },
        { id: 'stuck', label: "I'm stuck", message: "I'm stuck" },
      ],
      asset: assetId
        ? {
            id: assetId,
            url: opts.url ?? urls[assetId],
            title: `Title ${assetId}`,
            caption: `Caption for ${assetId}`,
            purpose: 'Reference',
            stage: opts.stage,
            transaction_type: opts.tx ?? 'all',
            width: 1000,
            height: 1500,
            look_for: [`Checkpoint ${assetId}`],
            next_action: 'Next action meaning.',
            warnings: ['Verify provider terms yourself.'],
          }
        : null,
    },
  }
}

const walkReply = (providerName: string, text = 'Agree on the item and price first.') =>
  json({
    reply: `Step 1 of 7 · Buying with ${providerName}\n\n${text}`,
    suggestions: ["I'm buying", 'See escrow services'],
    action: null,
    source: 'rules',
  })

const signedIn = () => json(SIGNED_IN)
const signedOut = () => json({ signed_in: false })

function sendComposer(text: string) {
  const input = screen.getByRole('textbox', { name: 'Ask Zeno' }) as HTMLInputElement
  fireEvent.change(input, { target: { value: text } })
  fireEvent.submit(input.closest('form')!)
}

beforeEach(() => {
  resetSession()
  router.replace.mockReset()
  router.push.mockReset()
})

afterEach(() => {
  vi.unstubAllGlobals()
  resetSession()
})

describe('Stage 2 escrow Zeno integration scenarios', () => {
  it('1. general escrow entry establishes the provider first, then activates the chosen visual guide', async () => {
    const bodies: Record<string, unknown>[] = []
    const stub = stubFetch({
      [SESSION]: signedIn(),
      [ASSISTANT]: (c) => {
        bodies.push(c.body as Record<string, unknown>)
        return json(vgPayload({ stage: 'provider_intro', stageIndex: 0, label: 'Start here', assetId: 'ke_homepage' }))
      },
    })

    render(<EscrowBox directory={DIRECTORY} />)
    // General button is the one in the Zeno box paragraph area, not a provider row's "Zeno, guide me".
    const trigger = screen.getByRole('button', { name: /Let Zeno guide me, step by step/i })
    fireEvent.click(trigger)

    // Provider selection comes first: no silent Kenya Escrow call, no old text-only opener.
    await screen.findByTestId('zeno-provider-picker')
    expect(stub.to(ASSISTANT)).toHaveLength(0)
    expect(stub.to(GUEST)).toHaveLength(0)
    expect(screen.queryByTestId('zeno-visual-card')).toBeNull()
    expect(screen.getByTestId('zeno-provider-choice-kenyaescrow')).toBeTruthy()
    expect(screen.getByTestId('zeno-provider-choice-tumalock')).toBeTruthy()

    fireEvent.click(screen.getByTestId('zeno-provider-choice-kenyaescrow'))
    await screen.findByTestId('zeno-visual-card')
    expect(bodies).toHaveLength(1)
    expect(bodies[0]!.message).toBe('Guide me through Kenya Escrow')
    expect((bodies[0]!.guide_context as Record<string, unknown>).provider_id).toBe('kenya_escrow')
    expect((screen.getByTestId('visual-card-image') as HTMLImageElement).src).toBe(R2_HOME)
  })

  it('1b. general escrow entry also accepts a typed provider name without guessing on non-matches', async () => {
    const stub = stubFetch({
      [SESSION]: signedIn(),
      [ASSISTANT]: json({ reply: 'Step 1 of 7 · Buying with TumaLock\n\nPick item.', suggestions: [], action: null }),
      [GUEST]: walkReply('TumaLock'),
    })
    render(<EscrowBox directory={DIRECTORY} />)
    fireEvent.click(screen.getByRole('button', { name: /Let Zeno guide me, step by step/i }))
    await screen.findByTestId('zeno-provider-picker')

    // A non-matching question goes to ordinary conversational Zeno, not a random provider.
    sendComposer('How do escrow fees work in general?')
    await waitFor(() => expect(stub.to(ASSISTANT)).toHaveLength(1))
    expect(stub.to(ASSISTANT)[0]!.body).toMatchObject({ message: 'How do escrow fees work in general?' })
    expect((stub.to(ASSISTANT)[0]!.body as Record<string, unknown>).guide_context).toBeUndefined()

    // Typing a listed provider name activates that provider through the same picker mechanism.
    sendComposer('TumaLock')
    await screen.findByText(/Step 1 of 7 · Buying with TumaLock/)
    expect(stub.to(ASSISTANT)).toHaveLength(2)
    expect(stub.to(ASSISTANT)[1]!.body).toMatchObject({ message: 'Walk me through paying with TumaLock' })
    expect(screen.queryByTestId('zeno-visual-card')).toBeNull()
  })

  it('2. Kenya Escrow-specific entry launches straight into the Kenya Escrow visual guide', async () => {
    const bodies: Record<string, unknown>[] = []
    const stub = stubFetch({
      [SESSION]: signedIn(),
      [ASSISTANT]: (c) => {
        bodies.push(c.body as Record<string, unknown>)
        return json(vgPayload({ stage: 'provider_intro', stageIndex: 0, label: 'Start here', assetId: 'ke_homepage' }))
      },
    })
    render(<EscrowBox directory={DIRECTORY} />)
    const keLi = screen.getByTestId('escrow-provider-kenyaescrow').closest('li')!
    fireEvent.click(within(keLi).getByRole('button', { name: 'Zeno, guide me' }))

    await screen.findByTestId('zeno-visual-card')
    expect(stub.to(ASSISTANT)).toHaveLength(1)
    expect(bodies[0]!.message).toBe('Guide me through Kenya Escrow')
    expect((bodies[0]!.guide_context as Record<string, unknown>).provider_id).toBe('kenya_escrow')
    expect(screen.queryByTestId('zeno-provider-picker')).toBeNull()
    expect((screen.getByTestId('visual-card-image') as HTMLImageElement).src).toBe(R2_HOME)
  })

  it('3. another provider entry never shows Kenya Escrow illustrations, even if a reply carried one', async () => {
    const bodies: Record<string, unknown>[] = []
    const stub = stubFetch({
      [SESSION]: signedIn(),
      [ASSISTANT]: (c) => {
        bodies.push(c.body as Record<string, unknown>)
        // Simulate a misbehaving server response attaching a KE card to TumaLock's turn.
        return json({
          ...vgPayload({ stage: 'provider_intro', stageIndex: 0, label: 'Start here', assetId: 'ke_homepage' }),
          reply: 'Step 1 of 7 · Buying with TumaLock\n\nAgree on the item first.',
        })
      },
    })
    render(<EscrowBox directory={DIRECTORY} />)
    const tumalockLi = screen.getByTestId('escrow-provider-tumalock').closest('li')!
    fireEvent.click(within(tumalockLi).getByRole('button', { name: 'Zeno, guide me' }))

    await screen.findByText(/Step 1 of 7 · Buying with TumaLock/)
    expect(bodies).toHaveLength(1)
    expect(bodies[0]!.message).toBe('Walk me through paying with TumaLock')
    expect(bodies[0]!.guide_context).toBeUndefined()
    expect(screen.queryByTestId('zeno-visual-card')).toBeNull()
    expect(screen.queryByTestId('visual-card-image')).toBeNull()
    expect(document.body.innerHTML).not.toContain(R2_HOME)
    expect(stub.to(ASSISTANT)).toHaveLength(1)
  })

  it('4. product transaction activates the product details illustration and type state', async () => {
    const bodies: Record<string, unknown>[] = []
    stubFetch({
      [SESSION]: signedIn(),
      [ASSISTANT]: (c) => {
        const body = c.body as Record<string, unknown>
        bodies.push(body)
        if (bodies.length === 1) {
          return json(vgPayload({ stage: 'provider_intro', stageIndex: 0, label: 'Start here', assetId: 'ke_homepage' }))
        }
        return json(
          vgPayload({
            stage: 'transaction_details',
            stageIndex: 1,
            label: 'Transaction details',
            tx: 'product',
            assetId: 'ke_product_details',
            text: 'Product details from the Airtel router reference.',
          }),
        )
      },
    })
    render(<EscrowBox directory={DIRECTORY} />)
    const keLi = screen.getByTestId('escrow-provider-kenyaescrow').closest('li')!
    fireEvent.click(within(keLi).getByRole('button', { name: 'Zeno, guide me' }))
    await screen.findByTestId('zeno-visual-card')

    sendComposer("I'm buying an Airtel router")
    await screen.findByText('Checkpoint ke_product_details')
    expect(bodies).toHaveLength(2)
    const ctx2 = bodies[1]!.guide_context as Record<string, unknown>
    expect(ctx2.stage).toBe('provider_intro')
    expect(ctx2.shown_asset_ids).toEqual(['ke_homepage'])
    const cards = screen.getAllByTestId('zeno-visual-card')
    expect(cards[cards.length - 1]!.getAttribute('data-stage')).toBe('transaction_details')
    expect((screen.getByAltText('Caption for ke_product_details') as HTMLImageElement).src).toBe(R2_PRODUCT)
  })

  it('5. service transaction switches the illustration and keeps service type on later turns', async () => {
    const bodies: Record<string, unknown>[] = []
    stubFetch({
      [SESSION]: signedIn(),
      [ASSISTANT]: (c) => {
        bodies.push(c.body as Record<string, unknown>)
        if (bodies.length === 1) {
          return json(vgPayload({ stage: 'provider_intro', stageIndex: 0, label: 'Start here', assetId: 'ke_homepage' }))
        }
        return json(
          vgPayload({
            stage: 'transaction_details',
            stageIndex: 1,
            label: 'Transaction details',
            tx: 'service',
            assetId: 'ke_service_details',
            text: 'Logo design service details.',
          }),
        )
      },
    })
    render(<EscrowBox directory={DIRECTORY} />)
    const keLi = screen.getByTestId('escrow-provider-kenyaescrow').closest('li')!
    fireEvent.click(within(keLi).getByRole('button', { name: 'Zeno, guide me' }))
    await screen.findByTestId('zeno-visual-card')

    sendComposer('I need a logo designed for my shop')
    await screen.findByAltText('Caption for ke_service_details')
    expect((screen.getByAltText('Caption for ke_service_details') as HTMLImageElement).src).toBe(R2_SERVICE)
    expect(screen.getByText('Checkpoint ke_service_details')).toBeTruthy()

    // Card controls (e.g. Continue) carry the service type forward in guide_context.
    fireEvent.click(screen.getByTestId('vg-continue'))
    await waitFor(() => expect(bodies).toHaveLength(3))
    const ctx3 = bodies[2]!.guide_context as Record<string, unknown>
    expect(bodies[2]!.message).toBe('Continue')
    expect(ctx3.transaction_type).toBe('service')
    expect(ctx3.stage).toBe('transaction_details')
    expect(ctx3.shown_asset_ids).toEqual(['ke_homepage', 'ke_service_details'])
  })

  it('6. existing deal context is retained from OrderView (provider preselected and via picker) without PII', async () => {
    const bodies: Record<string, unknown>[] = []
    stubFetch({
      [SESSION]: signedIn(),
      '/api/stores/orders/o1': json(order()),
      [ASSISTANT]: (c) => {
        bodies.push(c.body as Record<string, unknown>)
        return json(vgPayload({ stage: 'provider_intro', stageIndex: 0, label: 'Start here', assetId: 'ke_homepage' }))
      },
    })
    render(<OrderView orderId="o1" escrow={DIRECTORY} />)
    await screen.findByTestId('order-view')
    fireEvent.click(screen.getByRole('radio', { name: /Use an independent escrow service/ }))
    fireEvent.click(screen.getByRole('radio', { name: /Kenya Escrow/ }))

    fireEvent.click(await screen.findByRole('button', { name: 'Zeno, guide me through Kenya Escrow' }))
    await screen.findByTestId('zeno-visual-card')
    expect(bodies).toHaveLength(1)
    const ctx = bodies[0]!.guide_context as Record<string, unknown>
    expect(ctx.deal).toEqual({ item_description: 'Samsung A15', currency: 'KES', role: 'buyer', agreed_amount: 15300 })
    const raw = JSON.stringify(bodies[0])
    expect(raw).not.toContain('Kilimani')
    expect(raw).not.toContain('712345678')
    expect(raw).not.toContain('Only one in stock')
  })

  it('6b. OrderView with no provider chosen offers the picker and still retains deal context', async () => {
    const bodies: Record<string, unknown>[] = []
    stubFetch({
      [SESSION]: signedIn(),
      '/api/stores/orders/o1': json(order()),
      [ASSISTANT]: (c) => {
        bodies.push(c.body as Record<string, unknown>)
        return json(vgPayload({ stage: 'provider_intro', stageIndex: 0, label: 'Start here', assetId: 'ke_homepage' }))
      },
    })
    render(<OrderView orderId="o1" escrow={DIRECTORY} />)
    await screen.findByTestId('order-view')
    fireEvent.click(screen.getByRole('radio', { name: /Use an independent escrow service/ }))

    fireEvent.click(screen.getByRole('button', { name: 'Let Zeno guide me, step by step' }))
    await screen.findByTestId('zeno-provider-picker')
    expect(bodies).toHaveLength(0)

    fireEvent.click(screen.getByTestId('zeno-provider-choice-kenyaescrow'))
    await screen.findByTestId('zeno-visual-card')
    const ctx = bodies[0]!.guide_context as Record<string, unknown>
    expect(ctx.deal).toMatchObject({ item_description: 'Samsung A15', agreed_amount: 15300 })
  })

  it('7. guest without a selected provider gets a provider-selection journey (walkthrough or KE visual card)', async () => {
    const guestBodies: Record<string, unknown>[] = []
    stubFetch({
      [SESSION]: signedOut(),
      [GUEST]: (c) => {
        const body = c.body as Record<string, unknown>
        guestBodies.push(body)
        if (body.message === 'Walk me through paying with TumaLock') return walkReply('TumaLock')
        if (body.message === 'Guide me through Kenya Escrow') {
          return json(vgPayload({ stage: 'provider_intro', stageIndex: 0, label: 'Start here', assetId: 'ke_homepage' }))
        }
        return json({ reply: 'Ordinary guest answer.', suggestions: [], action: null })
      },
    })
    render(<EscrowBox directory={DIRECTORY} />)
    fireEvent.click(screen.getByRole('button', { name: /Let Zeno guide me, step by step/i }))

    await screen.findByTestId('zeno-provider-picker')
    await waitFor(() => expect(screen.getByTestId('zeno-guide').getAttribute('data-mode')).toBe('guest'))
    expect(guestBodies).toHaveLength(0)
    expect(screen.getByTestId('zeno-guest-banner').textContent).toContain('Basic guest guide')

    fireEvent.click(screen.getByTestId('zeno-provider-choice-tumalock'))
    await screen.findByText(/Step 1 of 7 · Buying with TumaLock/)
    expect(guestBodies).toHaveLength(1)
    expect(guestBodies[0]!.guide_context).toBeUndefined()
    expect(screen.queryByTestId('zeno-visual-card')).toBeNull()

  })

  it('7b. guest choosing Kenya Escrow from the picker gets the visual card on the public model-free route', async () => {
    const guestBodies: Record<string, unknown>[] = []
    stubFetch({
      [SESSION]: signedOut(),
      [GUEST]: (c) => {
        const body = c.body as Record<string, unknown>
        guestBodies.push(body)
        return json(vgPayload({ stage: 'provider_intro', stageIndex: 0, label: 'Start here', assetId: 'ke_homepage' }))
      },
    })
    render(<EscrowBox directory={DIRECTORY} />)
    fireEvent.click(screen.getByRole('button', { name: /Let Zeno guide me, step by step/i }))
    await screen.findByTestId('zeno-provider-picker')
    await waitFor(() => expect(screen.getByTestId('zeno-guide').getAttribute('data-mode')).toBe('guest'))
    expect(guestBodies).toHaveLength(0)

    fireEvent.click(screen.getByTestId('zeno-provider-choice-kenyaescrow'))
    await screen.findByTestId('zeno-visual-card')
    expect(guestBodies).toHaveLength(1)
    expect(guestBodies[0]!.message).toBe('Guide me through Kenya Escrow')
    expect((guestBodies[0]!.guide_context as Record<string, unknown>).provider_id).toBe('kenya_escrow')
    expect(screen.getByTestId('zeno-guide').getAttribute('data-mode')).toBe('guest')
    expect(screen.getByText('Guest visual reference guide · no AI')).toBeTruthy()
    expect((screen.getByTestId('visual-card-image') as HTMLImageElement).src).toBe(R2_HOME)
  })

  it('8. follow-up question after an image preserves visual-guide state and supports image retry recovery', async () => {
    const bodies: Record<string, unknown>[] = []
    stubFetch({
      [SESSION]: signedIn(),
      [ASSISTANT]: (c) => {
        bodies.push(c.body as Record<string, unknown>)
        if (bodies.length === 1) {
          return json(vgPayload({ stage: 'provider_intro', stageIndex: 0, label: 'Start here', assetId: 'ke_homepage' }))
        }
        if (bodies.length === 2) {
          return json(
            vgPayload({ stage: 'transaction_details', stageIndex: 1, label: 'Transaction details', tx: 'product', assetId: 'ke_product_details' }),
          )
        }
        // Dedup turn: same stage, asset omitted so it is not repeated.
        return json(
          vgPayload({
            stage: 'transaction_details',
            stageIndex: 1,
            label: 'Transaction details',
            tx: 'product',
            assetId: null,
            text: 'Staying on product details while answering your question.',
          }),
        )
      },
    })
    render(<EscrowBox directory={DIRECTORY} />)
    const keLi = screen.getByTestId('escrow-provider-kenyaescrow').closest('li')!
    fireEvent.click(within(keLi).getByRole('button', { name: 'Zeno, guide me' }))
    await screen.findByTestId('zeno-visual-card')

    sendComposer('What is an Airtel router price?')
    await screen.findByAltText('Caption for ke_product_details')
    // Image failure shows a useful recovery option and Retry re-mounts the image.
    const img = screen.getByAltText('Caption for ke_product_details')
    fireEvent.error(img)
    await screen.findByTestId('visual-card-image-fallback')
    expect(screen.getByText(/Your chat still works/)).toBeTruthy()
    fireEvent.click(screen.getByTestId('visual-card-image-retry'))
    const retried = await screen.findByAltText('Caption for ke_product_details')
    expect((retried as HTMLImageElement).src).toBe(R2_PRODUCT)

    // Follow-up question keeps stage, transaction_type, shown assets and active provider.
    sendComposer('What if the seller refuses to deliver?')
    await screen.findByText(/Staying on product details while answering your question/)
    expect(bodies).toHaveLength(3)
    const ctx = bodies[2]!.guide_context as Record<string, unknown>
    expect(ctx.provider_id).toBe('kenya_escrow')
    expect(ctx.stage).toBe('transaction_details')
    expect(ctx.transaction_type).toBe('product')
    expect(ctx.shown_asset_ids).toEqual(['ke_homepage', 'ke_product_details'])
    expect(screen.getByTestId('zeno-visual-compact')).toBeTruthy()
    // Earlier reference cards remain in the transcript.
    expect(screen.getAllByTestId('zeno-visual-card')).toHaveLength(3)
  })

  it('changing OrderView provider resets visual state so Kenya Escrow context and cards do not leak', async () => {
    const keBodies: Record<string, unknown>[] = []
    const tumalockBodies: Record<string, unknown>[] = []
    stubFetch({
      [SESSION]: signedIn(),
      '/api/stores/orders/o1': json(order()),
      [ASSISTANT]: (c) => {
        const b = c.body as Record<string, unknown>
        if (b.message === 'Walk me through paying with TumaLock') {
          tumalockBodies.push(b)
          // Even an unexpected visual_guide in payload is suppressed by provider gate.
          return json({ ...vgPayload({ stage: 'provider_intro', stageIndex: 0, label: 'Start here', assetId: 'ke_homepage' }), reply: 'Step 1 of 7 · Buying with TumaLock\n\nPick item.' })
        }
        keBodies.push(b)
        return json(vgPayload({ stage: 'provider_intro', stageIndex: 0, label: 'Start here', assetId: 'ke_homepage' }))
      },
    })
    render(<OrderView orderId="o1" escrow={DIRECTORY} />)
    await screen.findByTestId('order-view')
    fireEvent.click(screen.getByRole('radio', { name: /Use an independent escrow service/ }))
    fireEvent.click(screen.getByRole('radio', { name: /Kenya Escrow/ }))
    fireEvent.click(await screen.findByRole('button', { name: 'Zeno, guide me through Kenya Escrow' }))
    await screen.findByTestId('zeno-visual-card')
    expect(keBodies).toHaveLength(1)

    // Switch provider in OrderView (remounts the guide with the new key).
    fireEvent.click(screen.getByRole('button', { name: /Close Zeno's guide/ }))
    fireEvent.click(screen.getByRole('radio', { name: /TumaLock/ }))
    fireEvent.click(await screen.findByRole('button', { name: 'Zeno, guide me through TumaLock' }))
    await screen.findByText(/Step 1 of 7 · Buying with TumaLock/)
    expect(tumalockBodies).toHaveLength(1)
    expect(tumalockBodies[0]!.guide_context).toBeUndefined()
    expect(screen.queryByTestId('zeno-visual-card')).toBeNull()
    expect(screen.queryByTestId('visual-card-image')).toBeNull()
  })
})
