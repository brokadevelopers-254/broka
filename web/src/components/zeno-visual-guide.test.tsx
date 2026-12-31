// Visual Kenya Escrow guidance on the web storefront:
// - provider entry points (EscrowBox "Zeno, guide me") start Kenya Escrow in
//   visual guide mode and keep other providers (AminiTrust) on their old guide;
// - the screenshot card renders from media.broka.co.ke with checkpoints,
//   next-action meaning, warnings and Back/Continue/interactive chips;
// - guide_context continuity (stage, transaction_type, shown_asset_ids,
//   public deal hints) threads every turn, including dedup (asset: null) turns;
// - image error + Retry recovery and the full-screen zoom viewer (Escape closes
//   only the viewer, not the chat panel behind it).

import { fireEvent, render, screen, waitFor, within } from '@testing-library/react'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'

import { type EscrowDirectory, type EscrowProvider, UNDOCUMENTED_SETUP } from '@/lib/escrow-providers'
import { resetSession } from '@/lib/session-client'
import { json, stubFetch } from '@/test/fixtures'

import { EscrowBox } from './EscrowBox'
import { ZenoGuide } from './ZenoGuide'

const SESSION = '/api/stores/session'
const ASSISTANT = '/api/stores/zeno/assistant'
const GUEST = '/api/stores/zeno/escrow'

const R2_HOME = 'https://media.broka.co.ke/img/escrow_guides/01-homepage-example.webp'
const R2_PRODUCT = 'https://media.broka.co.ke/img/escrow_guides/02-product-details-airtel-router.webp'
const R2_SERVICE = 'https://media.broka.co.ke/img/escrow_guides/03-service-details-logo-design.webp'
const R2_PAYMENT = 'https://media.broka.co.ke/img/escrow_guides/04-payment-details-masked-demo.webp'

const signedInSession = () => json({ signed_in: true, user: { id: 'u1', name: 'Amina', phone: '+254712345678' } })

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

const directory = (): EscrowDirectory => ({
  providers: [provider('kenyaescrow', 'Kenya Escrow', 'kenyaescrow.com'), provider('aminitrust', 'AminiTrust', 'aminitrust.com')],
  disclaimer: 'Independent third-party escrow services.',
  notices: [],
})

function vgReply(opts: {
  stage: string
  stageIndex: number
  label: string
  tx?: 'product' | 'service' | null
  assetId?: string
  url?: string
  text?: string
}) {
  const urls: Record<string, string> = {
    ke_homepage: R2_HOME,
    ke_product_details: R2_PRODUCT,
    ke_service_details: R2_SERVICE,
    ke_payment_details: R2_PAYMENT,
  }
  const assetId = opts.assetId
  return json({
    reply: `Kenya Escrow guide · ${opts.label}\n\n${opts.text ?? 'Look at the reference screen.'}`,
    suggestions: ['What exactly is Kenya Escrow?'],
    action: { type: 'CALL', contact: 'Seller' },
    visual_guide: {
      provider_id: 'kenya_escrow',
      provider_name: 'Kenya Escrow',
      website: 'https://kenyaescrow.com',
      stage: opts.stage,
      stage_index: opts.stageIndex,
      stage_count: 3,
      stage_label: opts.label,
      transaction_type: opts.tx ?? null,
      controls: [
        ...(opts.stageIndex > 0 ? [{ id: 'back', label: 'Back', message: 'Back' }] : []),
        ...(opts.stageIndex < 2 ? [{ id: 'continue', label: 'Continue', message: 'Continue' }] : []),
        { id: 'sees_screen', label: 'I can see this screen', message: 'I can see this screen' },
        { id: 'different_screen', label: 'My screen looks different', message: 'My screen looks different' },
        { id: 'stuck', label: "I'm stuck", message: "I'm stuck" },
      ],
      asset: assetId
        ? {
            id: assetId,
            url: opts.url ?? urls[assetId],
            title: assetId === 'ke_service_details' ? 'Transaction details — service example' : `Title ${assetId}`,
            caption: `Caption for ${assetId}.`,
            purpose: 'Reference',
            stage: opts.stage,
            transaction_type: opts.tx ?? 'all',
            width: 1000,
            height: 1500,
            look_for: [`Look at ${assetId} checkpoint`],
            next_action: 'Next step explained here.',
            warnings: ['Demo figures and provider claims - verify yourself.'],
          }
        : null,
    },
  })
}

function typeAndSend(text: string) {
  const input = screen.getByPlaceholderText('Ask Zeno anything about escrow…')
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

describe('web storefront Kenya Escrow visual guidance', () => {
  it('runs the Kenya Escrow card in EscrowBox through product, service, payment and a dedup follow-up', async () => {
    const sentBodies: Record<string, unknown>[] = []
    let turn = 0
    const stub = stubFetch({
      [SESSION]: signedInSession(),
      [ASSISTANT]: (call) => {
        sentBodies.push(call.body as Record<string, unknown>)
        turn += 1
        if (turn === 1) return vgReply({ stage: 'provider_intro', stageIndex: 0, label: 'Introduction', assetId: 'ke_homepage' })
        if (turn === 2) {
          return vgReply({
            stage: 'transaction_details', stageIndex: 1, label: 'Transaction details', tx: 'product', assetId: 'ke_product_details',
            text: 'Router example details.',
          })
        }
        if (turn === 3) {
          return vgReply({
            stage: 'transaction_details', stageIndex: 1, label: 'Transaction details', tx: 'service', assetId: 'ke_service_details',
            text: 'Logo service example details.',
          })
        }
        if (turn === 4) {
          return vgReply({ stage: 'payment_details', stageIndex: 2, label: 'Payment information', tx: 'service', assetId: 'ke_payment_details' })
        }
        return vgReply({
          stage: 'payment_details', stageIndex: 2, label: 'Payment information', tx: 'service',
          text: 'Compact follow-up after payment image.',
        }).json().then((data) => {
          data.visual_guide.asset = null
          return json(data)
        })
      },
    })

    render(<EscrowBox directory={directory()} />)
    const aminitrustLi = screen.getByTestId('escrow-provider-aminitrust').closest('li')!
    const kenyaLi = screen.getByTestId('escrow-provider-kenyaescrow').closest('li')!
    expect(within(aminitrustLi).getByRole('button', { name: 'Zeno, guide me' })).toBeTruthy()

    fireEvent.click(within(kenyaLi).getByRole('button', { name: 'Zeno, guide me' }))

    // Turn 1: homepage card from R2 with checkpoints, next action, warnings and controls.
    await screen.findByText('Look at ke_homepage checkpoint')
    const imgs = screen.getAllByTestId('visual-card-image') as HTMLImageElement[]
    expect(imgs[0]!.src).toBe(R2_HOME)
    expect(screen.getByText('Stage 1 of 3')).toBeTruthy()
    expect(screen.getByTestId('visual-card-warnings').textContent).toContain('verify yourself')
    expect(screen.getByTestId('vg-continue')).toBeTruthy()
    expect(screen.queryByTestId('vg-back')).toBeNull()
    expect(stub.to(GUEST)).toHaveLength(0)
    expect((sentBodies[0]!.guide_context as { provider_id: string }).provider_id).toBe('kenya_escrow')

    // Turn 2: Continue -> product illustration; guide_context carries stage + shown_asset_ids.
    fireEvent.click(screen.getByTestId('vg-continue'))
    await screen.findByText('Look at ke_product_details checkpoint')
    const ctx2 = sentBodies[1]!.guide_context as { stage: string; shown_asset_ids: string[] }
    expect(sentBodies[1]!.message).toBe('Continue')
    expect(ctx2.stage).toBe('provider_intro')
    expect(ctx2.shown_asset_ids).toEqual(['ke_homepage'])

    // Turn 3: free-text service question -> switches to service illustration (same stage, never an extra step).
    typeAndSend('Actually I am paying for logo design, a service')
    await screen.findByText('Look at ke_service_details checkpoint')
    expect(screen.getAllByTestId('zeno-visual-controls')).toHaveLength(1) // only newest card's controls are live

    // Turn 4: Continue -> payment screen (buyer pays more demo screen).
    fireEvent.click(screen.getByTestId('vg-continue'))
    await screen.findByTestId('vg-back')
    await waitFor(() => expect((sentBodies[3]!.guide_context as { transaction_type?: string }).transaction_type).toBe('service'))

    // Payment picture is on screen; a follow-up where the server dedupes the picture
    // (asset: null) shows compact text instead of repeating it.
    expect(screen.getAllByTestId('visual-card-image').map((el) => (el as HTMLImageElement).src)).toContain(R2_PAYMENT)
    typeAndSend('What happens after I pay?')
    await screen.findByText('Compact follow-up after payment image.')
    expect(screen.getAllByTestId('zeno-visual-compact')).toHaveLength(1)
    expect(sentBodies).toHaveLength(5)
    const ctx5 = sentBodies[4]!.guide_context as { stage: string; shown_asset_ids: string[] }
    expect(ctx5.stage).toBe('payment_details')
    expect(ctx5.shown_asset_ids).toEqual(['ke_homepage', 'ke_product_details', 'ke_service_details', 'ke_payment_details'])
  })

  it('renders compact dedup turns without repeating the image and keeps stage context on follow-ups', async () => {
    const bodies: Record<string, unknown>[] = []
    let turn = 0
    stubFetch({
      [SESSION]: signedInSession(),
      [ASSISTANT]: (call) => {
        bodies.push(call.body as Record<string, unknown>)
        turn += 1
        if (turn === 1) {
          return vgReply({ stage: 'transaction_details', stageIndex: 1, label: 'Transaction details', tx: 'product', assetId: 'ke_product_details' })
        }
        // Turn 2 and 3: asset is null (dedup). Patch the response's asset to null explicitly.
        const r = vgReply({ stage: 'transaction_details', stageIndex: 1, label: 'Transaction details', tx: 'product', assetId: undefined, text: turn === 2 ? 'First compact answer.' : 'Second compact answer.' })
        return r.json().then((data) => {
          data.visual_guide.asset = null
          return json(data)
        })
      },
    })

    render(
      <ZenoGuide
        visualProviderId="kenyaescrow"
        visualDeal={{ role: 'buyer', itemDescription: 'Airtel router' }}
        prompt="Walk me through paying with Kenya Escrow"
      />,
    )
    fireEvent.click(screen.getByRole('button', { name: 'Let Zeno guide me, step by step' }))
    await screen.findByText('Look at ke_product_details checkpoint')
    // Public deal hints are sent; no counterparty fields.
    expect((bodies[0]!.guide_context as { deal: unknown }).deal).toEqual({ role: 'buyer', item_description: 'Airtel router' })

    typeAndSend('Why seven days?')
    await screen.findByText('First compact answer.')
    expect(screen.getByTestId('zeno-visual-compact')).toBeTruthy()
    // Only the original turn-1 picture exists in the DOM; the compact turn added none.
    expect(screen.getAllByTestId('visual-card-image')).toHaveLength(1)

    typeAndSend('Can I change the duration?')
    await screen.findByText('Second compact answer.')
    expect(screen.getAllByTestId('visual-card-image')).toHaveLength(1)
    const ctx3 = bodies[2]!.guide_context as { stage: string; transaction_type?: string; shown_asset_ids: string[] }
    expect(ctx3.stage).toBe('transaction_details')
    expect(ctx3.transaction_type).toBe('product')
    expect(ctx3.shown_asset_ids).toEqual(['ke_product_details'])
  })

  it('keeps non-visual providers like AminiTrust on the existing walkthrough (no guide_context sent)', async () => {
    const bodies: Record<string, unknown>[] = []
    stubFetch({
      [SESSION]: signedInSession(),
      [ASSISTANT]: (call) => {
        bodies.push(call.body as Record<string, unknown>)
        return json({ reply: 'Step 1 of 7 · Buying with AminiTrust\n\nCreate the order on AminiTrust.', suggestions: ['Next'] })
      },
    })

    render(<EscrowBox directory={directory()} />)
    const aminitrustLi = screen.getByTestId('escrow-provider-aminitrust').closest('li')!
    fireEvent.click(within(aminitrustLi).getByRole('button', { name: 'Zeno, guide me' }))
    await screen.findByText(/Create the order on AminiTrust/)
    expect('guide_context' in bodies[0]!).toBe(false)
    expect(screen.queryByTestId('zeno-visual-card')).toBeNull()
  })

  it('shows fallback and Retry on image failure and recovers without losing chat', async () => {
    stubFetch({
      [SESSION]: signedInSession(),
      [ASSISTANT]: () => vgReply({ stage: 'provider_intro', stageIndex: 0, label: 'Introduction', assetId: 'ke_homepage' }),
    })

    render(<ZenoGuide visualProviderId="kenyaescrow" />)
    fireEvent.click(screen.getByRole('button', { name: 'Let Zeno guide me, step by step' }))
    const img = await screen.findByTestId('visual-card-image')
    fireEvent.error(img)

    expect(await screen.findByText(/Reference image couldn't load/)).toBeTruthy()
    const retry = screen.getByTestId('visual-card-image-retry')
    fireEvent.click(retry)

    // Retry mounts a fresh <img> for the same R2 URL and clears the error fallback.
    const img2 = await screen.findByTestId('visual-card-image')
    expect((img2 as HTMLImageElement).src).toBe(R2_HOME)
    fireEvent.load(img2)
    await waitFor(() => expect(screen.queryByText(/Reference image couldn't load/)).toBeNull())
  })

  it('opens full-screen zoom viewer from the image and Escape closes only the viewer', async () => {
    stubFetch({
      [SESSION]: signedInSession(),
      [ASSISTANT]: () => vgReply({ stage: 'provider_intro', stageIndex: 0, label: 'Introduction', assetId: 'ke_homepage' }),
    })

    render(<ZenoGuide visualProviderId="kenyaescrow" />)
    fireEvent.click(screen.getByRole('button', { name: 'Let Zeno guide me, step by step' }))
    await screen.findByTestId('visual-card-image')
    fireEvent.load(screen.getByTestId('visual-card-image'))
    fireEvent.click(await screen.findByTestId('visual-card-image-tap'))

    const viewer = await screen.findByTestId('visual-image-viewer')
    expect(within(viewer).getByText('100%')).toBeTruthy()
    fireEvent.click(within(viewer).getByRole('button', { name: 'Zoom in' }))
    expect(within(viewer).getByText('175%')).toBeTruthy()

    fireEvent.keyDown(window, { key: 'Escape' })
    await waitFor(() => expect(screen.queryByTestId('visual-image-viewer')).toBeNull())
    // Chat dialog itself is still open.
    expect(screen.getByTestId('zeno-guide')).toBeTruthy()
  })

  it('runs a guest Kenya Escrow entry as the guest visual guide on the public route with guide_context', async () => {
    const guestBodies: Record<string, unknown>[] = []
    stubFetch({
      [SESSION]: json({ signed_in: false }),
      [ASSISTANT]: () => {
        throw new Error('guest visual guide must not call the AI assistant route')
      },
      [GUEST]: (call) => {
        guestBodies.push(call.body as Record<string, unknown>)
        return vgReply({ stage: 'provider_intro', stageIndex: 0, label: 'Introduction', assetId: 'ke_homepage' })
      },
    })

    render(<ZenoGuide visualProviderId="kenyaescrow" />)
    fireEvent.click(screen.getByRole('button', { name: 'Let Zeno guide me, step by step' }))
    await screen.findByTestId('zeno-visual-card')
    expect(guestBodies).toHaveLength(1)
    const ctx = guestBodies[0]!.guide_context as Record<string, unknown>
    expect(ctx.provider_id).toBe('kenya_escrow')
    expect(ctx.visual_guide).toBe(true)
    expect((screen.getByTestId('visual-card-image') as HTMLImageElement).src).toBe(R2_HOME)
    expect(screen.getByTestId('zeno-guide').getAttribute('data-mode')).toBe('guest')
  })

  it('never sends guide_context on the explicitly chosen basic guest checklist after a 401', async () => {
    const guestBodies: Record<string, unknown>[] = []
    stubFetch({
      [SESSION]: signedInSession(),
      [ASSISTANT]: json({ error: { code: 'SIGNED_OUT', message: 'Sign in again.' } }, 401),
      [GUEST]: (call) => {
        guestBodies.push(call.body as Record<string, unknown>)
        return json({ reply: 'Step 1 of 7 · Buying with Kenya Escrow\n\nFixed guest step.', suggestions: ['Next'] })
      },
    })

    render(<ZenoGuide visualProviderId="kenyaescrow" />)
    fireEvent.click(screen.getByRole('button', { name: 'Let Zeno guide me, step by step' }))
    fireEvent.click(await screen.findByTestId('zeno-guest-guide-button'))
    await screen.findByText(/Fixed guest step\./)
    expect(guestBodies).toHaveLength(1)
    expect('guide_context' in guestBodies[0]!).toBe(false)
    expect(screen.queryByTestId('zeno-visual-card')).toBeNull()
  })
})
