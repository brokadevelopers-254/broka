// BROKA's escrow explainer video (EscrowExplainerVideo.tsx), where it is
// shown (the escrow box, the store's home) and what it must leave alone.
//
// jsdom plays no media and lays nothing out, so these read what the page
// asks the browser for: the element and its attributes, what is mounted when,
// what is requested, and the stylesheet's own rules. That the file really
// plays from its host, in a real browser, and that nothing overflows a 320px
// screen, was measured in Chromium against the built site; the layout tests
// here keep the rules that make it true from being edited away.
import { readFileSync } from 'node:fs'
import { resolve } from 'node:path'

import { fireEvent, render, screen, within } from '@testing-library/react'
import { describe, expect, it, vi } from 'vitest'

import { directoryView, REQUIRED_NOTICE, UNAVAILABLE } from '@/lib/escrow-providers'
import { OPEN_IT_YOURSELF, ZENO_ESCROW } from '@/lib/safety'
import { storeView } from '@/lib/storefront'
import { storeFixture } from '@/test/fixtures'

import { EscrowBox } from './EscrowBox'
import { EscrowExplainerVideo } from './EscrowExplainerVideo'
import { StoreDetails } from './StoreDetails'
import { StoreLanding } from './StoreLanding'

vi.mock('next/navigation', () => ({ useRouter: () => ({ push: vi.fn() }) }))

// Written out, not imported: if the constant is edited, this fails.
const VIDEO = 'https://videos.broka.co.ke/education/escrow-explainer.mp4'

const playerIn = (root: ParentNode): HTMLVideoElement | null => root.querySelector('video')

// What GET /escrow-providers sends, as far as the box reads it.
const provider = (over: Record<string, unknown> = {}) => ({
  id: 'kenyaescrow',
  name: 'Kenya Escrow',
  status: 'under_review',
  review_label: 'Under review: not yet verified by Broka',
  website_url: 'https://kenyaescrow.com/',
  canonical_domain: 'kenyaescrow.com',
  summaries: { fees: 'A percentage plus a fixed charge', limits: 'KSh 50 to KSh 240,000', requirements: 'No account required.' },
  freshness: { warnings: ["BROKA has not yet verified this provider's pricing."] },
  not_to_be_confused_with: [{ name: 'Escrow Kenya', domain: 'escrowkenya.com' }],
  ...over,
})
const directory = () =>
  directoryView({
    providers: [provider(), provider({ id: 'econfirm', name: 'eConfirm', website_url: 'https://econfirm.co.ke/', canonical_domain: 'econfirm.co.ke', not_to_be_confused_with: [] })],
    disclosures: { main: REQUIRED_NOTICE },
  })

describe('the player', () => {
  it("is the browser's own <video>, playing the file from BROKA's video host", () => {
    render(<EscrowExplainerVideo />)
    const video = playerIn(screen.getByTestId('escrow-explainer'))!
    expect(video).toBeTruthy()
    expect(video.getAttribute('src')).toBe(VIDEO)
    // One address, the element's: no <source> list, no second copy, no iframe.
    expect(video.querySelector('source')).toBeNull()
    expect(document.querySelector('iframe')).toBeNull()
  })

  it("has the browser's controls, and leaves full screen to them", () => {
    render(<EscrowExplainerVideo />)
    const video = playerIn(document.body)!
    expect(video.controls).toBe(true)
    // `controlsList="nofullscreen"` is how a page takes the button away.
    expect(video.getAttribute('controlslist') ?? '').not.toMatch(/nofullscreen/i)
    expect(video.hasAttribute('disablepictureinpicture')).toBe(false)
  })

  it('plays inline on a phone and loads only its metadata', () => {
    render(<EscrowExplainerVideo />)
    const video = playerIn(document.body)!
    expect(video.hasAttribute('playsinline')).toBe(true)
    expect(video.getAttribute('preload')).toBe('metadata')
    // The host sends no CORS headers: asking for them would refuse a playable file.
    expect(video.hasAttribute('crossorigin')).toBe(false)
  })

  it('never starts by itself: no autoplay, and nothing calls play()', () => {
    const play = vi.spyOn(HTMLMediaElement.prototype, 'play').mockResolvedValue(undefined)
    render(<EscrowExplainerVideo />)
    const video = playerIn(document.body)!
    expect(video.autoplay).toBe(false)
    expect(video.hasAttribute('autoplay')).toBe(false)
    expect(video.muted).toBe(false)
    expect(video.loop).toBe(false)
    // An attribute check misses a script that starts it after mounting.
    expect(play).not.toHaveBeenCalled()
  })

  it('is named, with its length, for a screen reader', () => {
    render(<EscrowExplainerVideo />)
    expect(screen.getByLabelText('BROKA escrow explainer video, 1 minute 15 seconds')).toBe(playerIn(document.body))
    expect(screen.getByText('1:15')).toBeTruthy()
  })

  it("says so when the video can't be loaded, and says nothing while it is fine", () => {
    render(<EscrowExplainerVideo />)
    expect(screen.queryByTestId('escrow-explainer-failed')).toBeNull()
    fireEvent.error(playerIn(document.body)!)
    expect(screen.getByTestId('escrow-explainer-failed').textContent).toContain('could not be loaded')
  })

  it('also says so when the browser failed before the page could listen', () => {
    // The player is in the page's HTML, so a dead connection fails the file
    // (69 ms, in Chrome) before React attaches onError: the element, not the
    // event, is what is left to read.
    //
    // jsdom has no media pipeline, hence no `error` to spy on: stand one in on
    // the prototype, and take it away again.
    Object.defineProperty(HTMLMediaElement.prototype, 'error', { configurable: true, get: () => ({ code: 4 }) })
    try {
      render(<EscrowExplainerVideo />)
      expect(screen.getByTestId('escrow-explainer-failed')).toBeTruthy()
    } finally {
      delete (HTMLMediaElement.prototype as { error?: unknown }).error
    }
  })

  it('says nothing when the element has no error', () => {
    // The other half of the above: an effect that always shows the message
    // would pass that test too.
    render(<EscrowExplainerVideo />)
    expect(screen.queryByTestId('escrow-explainer-failed')).toBeNull()
  })
})

describe('folded into one row', () => {
  it('asks for nothing until it is opened, then shows the player, and removes it when closed', () => {
    const { container } = render(<EscrowExplainerVideo fold />)
    const row = screen.getByRole('button', { name: /Watch how escrow works/ })
    expect(row.getAttribute('aria-expanded')).toBe('false')
    // Not mounted, so not requested: a cart or a product page costs no video data.
    expect(playerIn(container)).toBeNull()

    fireEvent.click(row)
    expect(row.getAttribute('aria-expanded')).toBe('true')
    expect(playerIn(container)!.getAttribute('src')).toBe(VIDEO)

    // Closed, the player is gone - it cannot keep playing where nobody sees it.
    fireEvent.click(row)
    expect(row.getAttribute('aria-expanded')).toBe('false')
    expect(playerIn(container)).toBeNull()
  })

  it('opens without playing', () => {
    const play = vi.spyOn(HTMLMediaElement.prototype, 'play').mockResolvedValue(undefined)
    render(<EscrowExplainerVideo fold />)
    fireEvent.click(screen.getByRole('button'))
    expect(playerIn(document.body)!.autoplay).toBe(false)
    expect(play).not.toHaveBeenCalled()
  })
})

describe('in the escrow box (the store details, the cart, a product page)', () => {
  it('is in the box, below its heading and above the list of providers', () => {
    render(<EscrowBox directory={directory()} />)
    const box = screen.getByTestId('escrow-box')
    const explainer = within(box).getByTestId('escrow-explainer')
    expect(playerIn(explainer)!.getAttribute('src')).toBe(VIDEO)

    const before = (a: Node, b: Node) => Boolean(a.compareDocumentPosition(b) & Node.DOCUMENT_POSITION_FOLLOWING)
    expect(before(within(box).getByRole('heading', { name: 'Pay with escrow' }), explainer)).toBe(true)
    expect(before(explainer, box.querySelector('ul')!)).toBe(true)
    // ...and not part of the list itself.
    expect(box.querySelector('ul')!.contains(explainer)).toBe(false)
  })

  it('leaves every provider, link, warning and notice as it was', () => {
    render(<EscrowBox directory={directory()} />)
    const box = screen.getByTestId('escrow-box')

    // The providers' own sites are still the only links, each opening safely.
    const links = within(box).getAllByRole('link')
    expect(links.map((a) => a.getAttribute('href'))).toEqual(['https://kenyaescrow.com/', 'https://econfirm.co.ke/'])
    for (const a of links) {
      expect(a.getAttribute('target')).toBe('_blank')
      expect(a.getAttribute('rel')).toBe('noopener noreferrer nofollow')
    }
    expect(box.querySelectorAll('ul > li')).toHaveLength(2)
    // Each provider keeps its own warning.
    const warnings = within(box).getAllByTestId('escrow-warning')
    expect(warnings).toHaveLength(2)
    for (const w of warnings) expect(w.textContent).toContain('not yet verified')
    expect(box.textContent).toContain('Not the same company as Escrow Kenya (escrowkenya.com).')

    // The rules, the notice BROKA must show, and Zeno's line.
    expect(box.textContent).toContain(OPEN_IT_YOURSELF)
    expect(box.textContent).toContain(ZENO_ESCROW)
    expect(box.textContent).toContain(REQUIRED_NOTICE)
    // And the video's own words promise nothing the box does not.
    expect(box.textContent).not.toMatch(/guaranteed|fully safe|100% safe|Broka approved|risk[- ]free|buyer protection/i)
  })

  it('shows it when the list could not be loaded, beside the notice that says so', () => {
    render(<EscrowBox directory={UNAVAILABLE} />)
    const box = screen.getByTestId('escrow-box')
    expect(playerIn(within(box).getByTestId('escrow-explainer'))).toBeTruthy()
    expect(within(box).getByTestId('escrow-unavailable').textContent).toContain('could not be loaded')
    expect(box.textContent).toContain(REQUIRED_NOTICE)
    expect(within(box).queryAllByRole('link')).toHaveLength(0)
  })

  it('is one folded row in the compact box, so the warning stays where it was', () => {
    render(<EscrowBox compact directory={directory()} />)
    const box = screen.getByTestId('escrow-box')
    expect(playerIn(box)).toBeNull()
    const row = within(box).getByRole('button', { name: /Watch how escrow works/ })
    // A button, not a link: the box's links are the services' alone.
    expect(within(box).getAllByRole('link')).toHaveLength(2)
    expect(box.textContent).toContain(OPEN_IT_YOURSELF)

    fireEvent.click(row)
    expect(playerIn(box)!.getAttribute('src')).toBe(VIDEO)
    expect(within(box).getAllByRole('link')).toHaveLength(2)
  })

  it("is the open player on the store's details page, in the Buying safely section", () => {
    render(<StoreDetails view={storeView(storeFixture())} escrow={directory()} />)
    const safety = screen.getByRole('heading', { name: 'Buying safely' }).parentElement!
    expect(playerIn(within(safety).getByTestId('escrow-box'))!.getAttribute('src')).toBe(VIDEO)
    // The section's own advice is all still there.
    expect(within(safety).getByText('Pay the store directly.')).toBeTruthy()
    expect(within(safety).getByText('See it before you pay.')).toBeTruthy()
  })
})

describe("on a store's home page, before shopping", () => {
  const home = (over = {}) => (
    <StoreLanding view={storeView(storeFixture(over))} storeId="s1" products={[]} categories={[]} />
  )

  it('offers the explainer in one folded row, and plays nothing until it is opened', () => {
    const fetch = vi.fn()
    vi.stubGlobal('fetch', fetch)
    render(home())
    const entry = screen.getByTestId('escrow-explainer')
    const row = within(entry).getByRole('button', { name: /New to escrow\? Watch how it works/ })
    expect(row.getAttribute('aria-expanded')).toBe('false')
    expect(playerIn(document.body)).toBeNull()

    fireEvent.click(row)
    expect(playerIn(entry)!.getAttribute('src')).toBe(VIDEO)
    expect(playerIn(entry)!.autoplay).toBe(false)
    // Showing it needs nothing from the API: not on load, not on opening.
    expect(fetch).not.toHaveBeenCalled()
  })

  it("points to the store's own escrow services instead of repeating them", () => {
    render(home())
    fireEvent.click(screen.getByRole('button', { name: /New to escrow/ }))
    expect(screen.getByRole('link', { name: /Escrow services and safety advice/ }).getAttribute('href')).toBe(
      '/store/clanix/about#safety-title',
    )
    // No second directory: no escrow box, and no provider link, on the home page.
    expect(screen.queryByTestId('escrow-box')).toBeNull()
    expect(document.querySelectorAll('a[target="_blank"]')).toHaveLength(0)
  })

  it('sits with the shopping, not with a paused store that sells nothing', () => {
    render(home({ is_active: false }))
    expect(screen.queryByTestId('escrow-explainer')).toBeNull()
  })
})

describe('layout: the player never makes a phone scroll sideways', () => {
  // A <video> takes the width of its file (1112px) unless told otherwise, and
  // that is how a mobile layout usually breaks. jsdom can't measure it; this
  // holds the rules that stop it.
  const css = readFileSync(resolve(process.cwd(), 'src/components/EscrowExplainerVideo.module.css'), 'utf8')
  const rule = (selector: string) => {
    const m = css.match(new RegExp(`(?:^|\\n)${selector.replace('.', '\\.')}\\s*\\{([^}]*)\\}`))
    expect(m, `${selector} has a rule`).not.toBeNull()
    return m![1]!
  }

  it("sizes the video from its parent, not from its file", () => {
    const video = rule('.video')
    expect(video).toMatch(/\bwidth:\s*100%/)
    expect(video).toMatch(/max-width:\s*100%/)
    expect(video).toMatch(/object-fit:\s*contain/)
  })

  it('gives the player its height from a 16:9 frame, and a cap to its width', () => {
    expect(rule('.frame')).toMatch(/aspect-ratio:\s*16\s*\/\s*9/)
    expect(rule('.frame')).toMatch(/overflow:\s*hidden/)
    expect(rule('.player')).toMatch(/min-width:\s*0/)
    expect(rule('.player')).toMatch(/max-width:\s*\d+px/)
  })

  it('sets no fixed width but the play mark', () => {
    const fixed = [...css.matchAll(/(?<![\w-])(?:min-)?width:\s*(\d+)px/g)].map((m) => Number(m[1]))
    expect(fixed.length).toBeGreaterThan(0)
    expect(Math.max(...fixed)).toBeLessThanOrEqual(40)
  })
})
