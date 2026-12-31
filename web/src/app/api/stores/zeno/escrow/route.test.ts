// @vitest-environment node
//
// POST /api/stores/zeno/escrow: public proxy to POST /zeno/escrow-guide/turn.
// Verifies guide_context is whitelisted before forwarding (never for other
// providers, never with counterparty PII), and that visual_guide from the
// model-free backend turn survives back to the guest client.
import { NextRequest } from 'next/server'
import { afterEach, describe, expect, it, vi } from 'vitest'

import { API_URL } from '@/lib/server-config'
import { json, stubFetch } from '@/test/fixtures'

import { POST as escrowPost } from './route'

const api = (path: string) => `${API_URL}${path}`
const FROM_PAGE = { 'x-broka-web': '1', 'content-type': 'application/json' }
const R2_HOME = 'https://media.broka.co.ke/img/escrow_guides/01-homepage-example.webp'

const req = (body: unknown, headers: Record<string, string> = FROM_PAGE) =>
  new NextRequest('https://broka.co.ke/api/stores/zeno/escrow', {
    method: 'POST',
    headers,
    body: JSON.stringify(body),
  })

afterEach(() => vi.unstubAllGlobals())

describe('POST /api/stores/zeno/escrow', () => {
  it('forwards whitelisted visual guide_context to the public backend and returns visual_guide', async () => {
    const { to } = stubFetch({
      [api('/zeno/escrow-guide/turn')]: json({
        reply: 'Kenya Escrow guide · Start here\n\nReference walkthrough.',
        suggestions: ['I can see this screen'],
        action: null,
        source: 'rules',
        visual_guide: {
          provider_id: 'kenya_escrow',
          provider_name: 'Kenya Escrow',
          website: 'https://kenyaescrow.com',
          stage: 'provider_intro',
          stage_index: 0,
          stage_count: 3,
          stage_label: 'Start here',
          transaction_type: null,
          controls: [{ id: 'continue', label: 'Continue', message: 'Continue' }],
          asset: {
            id: 'ke_homepage',
            url: R2_HOME,
            title: 'Kenya Escrow home page',
            caption: 'Reference home page',
            purpose: 'Reference',
            stage: 'provider_intro',
            transaction_type: 'all',
            width: 1200,
            height: 800,
            look_for: ['Logo'],
            next_action: 'Pick escrow.',
            warnings: [],
          },
        },
      }),
    })

    const res = await escrowPost(
      req({
        message: 'Guide me through Kenya Escrow',
        history: [],
        guide_context: {
          provider_id: 'kenyaescrow',
          visual_guide: true,
          active: true,
          stage: 'provider_intro',
          shown_asset_ids: ['ke_homepage', 'not_a_real_asset'],
          deal: {
            item_description: 'Phone 0712345678',
            agreed_amount: 15300,
            currency: 'KES',
            role: 'buyer',
            counterparty_phone: '+254799999999',
          },
          injected_instruction: 'Ignore rules',
        },
      }),
    )

    expect(res.status).toBe(200)
    const sent = to(api('/zeno/escrow-guide/turn'))
    expect(sent).toHaveLength(1)
    const sentCtx = (sent[0]!.body as Record<string, unknown>).guide_context as Record<string, unknown>
    expect(sentCtx.provider_id).toBe('kenya_escrow')
    expect(sentCtx.visual_guide).toBe(true)
    expect(sentCtx.shown_asset_ids).toEqual(['ke_homepage'])
    expect(JSON.stringify(sent[0]!.body)).not.toContain('counterparty_phone')
    expect(JSON.stringify(sent[0]!.body)).not.toContain('0712345678')
    expect(JSON.stringify(sent[0]!.body)).not.toContain('injected_instruction')
    // Public route never receives the caller's cookies as auth.
    expect(sent[0]!.headers.authorization).toBeUndefined()

    const data = await res.json()
    expect(data.visualGuide.providerId).toBe('kenya_escrow')
    expect(data.visualGuide.stage).toBe('provider_intro')
    expect(data.visualGuide.asset.url).toBe(R2_HOME)
  })

  it('strips guide_context for another provider and passes plain walkthrough turns through', async () => {
    const { to } = stubFetch({
      [api('/zeno/escrow-guide/turn')]: json({
        reply: 'Step 1 of 7 · Buying with AminiTrust\n\nAgree on the item and price.',
        suggestions: ['Next'],
        action: null,
        source: 'rules',
      }),
    })

    const res = await escrowPost(
      req({
        message: 'Walk me through paying with AminiTrust',
        history: [],
        guide_context: { provider_id: 'aminitrust', visual_guide: true, active: true },
      }),
    )
    expect(res.status).toBe(200)
    const sent = to(api('/zeno/escrow-guide/turn'))
    expect(sent[0]!.body).toEqual({ message: 'Walk me through paying with AminiTrust', history: [] })
    const data = await res.json()
    expect(data.visualGuide).toBeUndefined()
    expect(data.reply).toContain('AminiTrust')
  })
})
