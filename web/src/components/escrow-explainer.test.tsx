// BROKA's escrow explainer (EscrowExplainerVideo.tsx): a large preview card -
// the video's picture, a play button and its length - wherever a buyer decides
// how to pay (the escrow box: the store's details, the cart, a product page)
// and on a store's home. The video itself is fetched only when play is pressed.
//
// jsdom plays no media and lays nothing out, so these read what the page asks
// the browser for: which elements exist when, what is requested, the attributes
// the browser acts on, and the stylesheet's own rules. That the file really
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

// Written out, not imported: if a constant is edited, these fail.
const VIDEO = 'https://videos.broka.co.ke/education/escrow-explainer.mp4'
const THUMBNAIL = 'https://videos.broka.co.ke/education/escrow-explainer-thumbnail.webp'

const videoIn = (root: ParentNode): HTMLVideoElement | null => root.querySelector('video')
const pictureIn = (root: ParentNode): HTMLImageElement | null => root.querySelector('img')
const playButton = (root: HTMLElement = document.body) =>
  within(root).getByRole('button', { name: /Play the escrow explainer video/ })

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
    providers: [provider(), provider({ id: 'aminitrust', name: 'AminiTrust', website_url: 'https://aminitrust.com/escrow.html', canonical_domain: 'aminitrust.com', not_to_be_confused_with: [] })],
    disclosures: { main: REQUIRED_NOTICE },
  })

describe('the preview card', () => {
  it("is BROKA's own picture of the video, from the video host, with a play button and the length", () => {
    render(<EscrowExplainerVideo />)
    const card = screen.getByTestId('escrow-explainer')
    expect(pictureIn(card)!.getAttribute('src')).toBe(THUMBNAIL)
    expect(playButton(card)).toBeTruthy()
    expect(within(card).getByText('1:15')).toBeTruthy()
    expect(within(card).getByText('How escrow works')).toBeTruthy()
  })

  it('loads the picture lazily, with its size, so the page does not jump and a slow page is not held up', () => {
    render(<EscrowExplainerVideo />)
    const picture = pictureIn(document.body)!
    expect(picture.getAttribute('loading')).toBe('lazy')
    expect(picture.getAttribute('width')).toBe('1112')
    expect(picture.getAttribute('height')).toBe('624')
    // The button names it; the picture only decorates it.
    expect(picture.getAttribute('alt')).toBe('')
  })

  it('has NO video on it: nothing of the 19.8 MB file is asked for until play is pressed', () => {
    const { container } = render(<EscrowExplainerVideo />)
    expect(videoIn(container)).toBeNull()
    expect(container.querySelector('source')).toBeNull()
    expect(container.querySelector('iframe')).toBeNull()
    // ...and the file's address appears nowhere in what the page serves.
    expect(container.innerHTML).not.toContain('escrow-explainer.mp4')
  })

  it('does not start anything on its own: no autoplay attribute, no play() call, on render or on hover', () => {
    const play = vi.spyOn(HTMLMediaElement.prototype, 'play').mockResolvedValue(undefined)
    render(<EscrowExplainerVideo />)
    fireEvent.mouseOver(playButton())
    fireEvent.focus(playButton())
    expect(play).not.toHaveBeenCalled()
    expect(document.querySelector('[autoplay]')).toBeNull()
  })

  it('takes the picture out when it is not on the host yet - no broken-image mark on the card', () => {
    // It is a separate object next to the MP4 and has to be uploaded; until
    // then the card must still look like a card (Chrome drew a broken-image
    // icon in its corner), and the button must still work.
    render(<EscrowExplainerVideo />)
    expect(pictureIn(document.body)).not.toBeNull()
    fireEvent.error(pictureIn(document.body)!)
    expect(pictureIn(document.body)).toBeNull()
    expect(playButton()).toBeTruthy()
    expect(screen.getByText('1:15')).toBeTruthy()
    // ...and it still plays.
    fireEvent.click(playButton())
    expect(videoIn(document.body)!.getAttribute('src')).toBe(VIDEO)
  })

  it('also takes it out when the browser gave up on it before the page could listen', () => {
    // The picture is in the page's HTML, so a 404 can be over before React
    // attaches onError: a finished image with no width is what is left to read.
    const complete = Object.getOwnPropertyDescriptor(HTMLImageElement.prototype, 'complete')
    Object.defineProperty(HTMLImageElement.prototype, 'complete', { configurable: true, get: () => true })
    try {
      render(<EscrowExplainerVideo />)
      expect(pictureIn(document.body)).toBeNull()
      expect(playButton()).toBeTruthy()
    } finally {
      if (complete) Object.defineProperty(HTMLImageElement.prototype, 'complete', complete)
      else delete (HTMLImageElement.prototype as { complete?: unknown }).complete
    }
  })

  it('keeps a picture that is still on its way: not finished is not missing', () => {
    // jsdom never fetches, so `complete` is false for an image with an address:
    // the same as one the browser has not got to yet (loading="lazy").
    render(<EscrowExplainerVideo />)
    expect(pictureIn(document.body)!.complete).toBe(false)
    expect(pictureIn(document.body)).not.toBeNull()
  })
})

describe('pressing play', () => {
  it("replaces the picture with the browser's own <video>, playing the file from BROKA's video host", () => {
    render(<EscrowExplainerVideo />)
    const card = screen.getByTestId('escrow-explainer')
    fireEvent.click(playButton(card))
    const video = videoIn(card)!
    expect(video).toBeTruthy()
    expect(video.getAttribute('src')).toBe(VIDEO)
    // One address, the element's: no <source> list, no second copy, no iframe.
    expect(video.querySelector('source')).toBeNull()
    expect(card.querySelector('iframe')).toBeNull()
    // The picture and the button give way to it, in the same frame.
    expect(pictureIn(card)).toBeNull()
    expect(within(card).queryByRole('button', { name: /Play the escrow explainer video/ })).toBeNull()
  })

  it("has the browser's controls, and leaves full screen to them", () => {
    render(<EscrowExplainerVideo />)
    fireEvent.click(playButton())
    const video = videoIn(document.body)!
    expect(video.controls).toBe(true)
    // `controlsList="nofullscreen"` is how a page takes the button away.
    expect(video.getAttribute('controlslist') ?? '').not.toMatch(/nofullscreen/i)
    expect(video.hasAttribute('disablepictureinpicture')).toBe(false)
  })

  it('plays inline on a phone, asks only for metadata first, and asks for no CORS it would be refused', () => {
    render(<EscrowExplainerVideo />)
    fireEvent.click(playButton())
    const video = videoIn(document.body)!
    expect(video.hasAttribute('playsinline')).toBe(true)
    expect(video.getAttribute('preload')).toBe('metadata')
    // The host sends no CORS headers: asking for them would refuse a playable file.
    expect(video.hasAttribute('crossorigin')).toBe(false)
  })

  it('starts the video itself, once, from the press - and sets no autoplay, mute or loop', () => {
    const play = vi.spyOn(HTMLMediaElement.prototype, 'play').mockResolvedValue(undefined)
    render(<EscrowExplainerVideo />)
    expect(play).not.toHaveBeenCalled()
    fireEvent.click(playButton())
    expect(play).toHaveBeenCalledTimes(1)
    const video = videoIn(document.body)!
    expect(video.hasAttribute('autoplay')).toBe(false)
    expect(video.muted).toBe(false)
    expect(video.loop).toBe(false)
  })

  it('does not break when the browser refuses to start it: the controls are there to press', async () => {
    const refused = vi.fn().mockRejectedValue(new DOMException('not allowed', 'NotAllowedError'))
    vi.spyOn(HTMLMediaElement.prototype, 'play').mockImplementation(refused)
    render(<EscrowExplainerVideo />)
    fireEvent.click(playButton())
    await Promise.resolve()
    expect(videoIn(document.body)!.controls).toBe(true)
    expect(screen.queryByTestId('escrow-explainer-failed')).toBeNull()
  })

  it('keeps a keyboard and a screen reader on the video the press put where the button was', () => {
    // In a browser a <video controls> takes focus (checked in Chrome: the
    // active element is the video after Enter on the button). jsdom has no
    // idea a media element with controls is focusable, so say so; what is
    // under test is that the component asks for it.
    const focus = vi.spyOn(HTMLMediaElement.prototype, 'focus')
    render(<EscrowExplainerVideo />)
    fireEvent.click(playButton())
    expect(focus).toHaveBeenCalledTimes(1)
    expect(focus.mock.contexts[0]).toBe(videoIn(document.body))
  })

  it('is named, with its length, for a screen reader', () => {
    render(<EscrowExplainerVideo />)
    expect(screen.getByRole('button', { name: 'Play the escrow explainer video, 1 minute 15 seconds' })).toBeTruthy()
    fireEvent.click(playButton())
    expect(screen.getByLabelText('BROKA escrow explainer video, 1 minute 15 seconds')).toBe(videoIn(document.body))
  })

  it("says so when the video can't be loaded, and says nothing while it is fine", () => {
    render(<EscrowExplainerVideo />)
    fireEvent.click(playButton())
    expect(screen.queryByTestId('escrow-explainer-failed')).toBeNull()
    fireEvent.error(videoIn(document.body)!)
    expect(screen.getByTestId('escrow-explainer-failed').textContent).toContain('could not be loaded')
  })
})

describe('in the escrow box (the store details, the cart, a product page)', () => {
  it('is the same large card in the full box and in the compact one', () => {
    for (const compact of [false, true]) {
      const { unmount } = render(<EscrowBox compact={compact} directory={directory()} />)
      const box = screen.getByTestId('escrow-box')
      const card = within(box).getByTestId('escrow-explainer')
      expect(pictureIn(card)!.getAttribute('src')).toBe(THUMBNAIL)
      expect(playButton(card)).toBeTruthy()
      // Never the small folded row it used to be in the compact box.
      expect(within(box).queryByRole('button', { name: /Watch how escrow works/ })).toBeNull()
      expect(videoIn(box)).toBeNull()
      unmount()
    }
  })

  it('is in the box, below its heading and above the list of providers', () => {
    render(<EscrowBox directory={directory()} />)
    const box = screen.getByTestId('escrow-box')
    const card = within(box).getByTestId('escrow-explainer')
    const before = (a: Node, b: Node) => Boolean(a.compareDocumentPosition(b) & Node.DOCUMENT_POSITION_FOLLOWING)
    expect(before(within(box).getByRole('heading', { name: 'Pay with escrow' }), card)).toBe(true)
    expect(before(card, box.querySelector('ul')!)).toBe(true)
    // ...and not part of the list itself.
    expect(box.querySelector('ul')!.contains(card)).toBe(false)
  })

  it('leaves every provider, warning and notice as it was', () => {
    for (const compact of [false, true]) {
      const { unmount } = render(<EscrowBox compact={compact} directory={directory()} />)
      const box = screen.getByTestId('escrow-box')

      // A provider is a button into "Prepare your deal", not a link to its site: the box has no
      // link to a provider's own address at all.
      expect(within(box).queryAllByRole('link')).toHaveLength(0)
      const providers = within(box).getAllByRole('button', { name: /Prepare, then open/ })
      expect(providers.map((b) => b.getAttribute('data-testid'))).toEqual(['escrow-provider-kenyaescrow', 'escrow-provider-aminitrust'])
      expect(box.querySelectorAll('ul > li')).toHaveLength(2)
      // Each provider keeps its own warning.
      const warnings = within(box).getAllByTestId('escrow-warning')
      expect(warnings).toHaveLength(2)
      for (const w of warnings) expect(w.textContent).toContain('not yet verified')
      // The full box says more about each service than the compact one does
      // (that was always so): which look-alike site it is not.
      if (!compact) expect(box.textContent).toContain('Not the same company as Escrow Kenya (escrowkenya.com).')

      // The rules, the notice BROKA must show, and Zeno's line.
      expect(box.textContent).toContain(OPEN_IT_YOURSELF)
      expect(box.textContent).toContain(ZENO_ESCROW)
      expect(box.textContent).toContain(REQUIRED_NOTICE)
      // And the card's own words promise nothing the box does not.
      expect(box.textContent).not.toMatch(/guaranteed|fully safe|100% safe|Broka approved|risk[- ]free|buyer protection/i)
      unmount()
    }
  })

  it('shows it when the list could not be loaded, beside the notice that says so', () => {
    render(<EscrowBox directory={UNAVAILABLE} />)
    const box = screen.getByTestId('escrow-box')
    expect(playButton(within(box).getByTestId('escrow-explainer'))).toBeTruthy()
    expect(within(box).getByTestId('escrow-unavailable').textContent).toContain('could not be loaded')
    expect(box.textContent).toContain(REQUIRED_NOTICE)
    expect(within(box).queryAllByRole('link')).toHaveLength(0)
  })

  it('plays in the box, and leaves the providers where they were', () => {
    render(<EscrowBox compact directory={directory()} />)
    const box = screen.getByTestId('escrow-box')
    fireEvent.click(playButton(box))
    expect(videoIn(box)!.getAttribute('src')).toBe(VIDEO)
    expect(within(box).getAllByRole('button', { name: /Prepare, then open/ })).toHaveLength(2)
    expect(within(box).queryAllByRole('link')).toHaveLength(0)
    expect(box.textContent).toContain(OPEN_IT_YOURSELF)
  })

  it("is on the store's details page, in the Buying safely section, beside its own advice", () => {
    render(<StoreDetails view={storeView(storeFixture())} escrow={directory()} />)
    const safety = screen.getByRole('heading', { name: 'Buying safely' }).parentElement!
    expect(pictureIn(within(safety).getByTestId('escrow-box'))!.getAttribute('src')).toBe(THUMBNAIL)
    expect(within(safety).getByText('Pay the store directly.')).toBeTruthy()
    expect(within(safety).getByText('See it before you pay.')).toBeTruthy()
  })
})

describe("on a store's home page, before shopping", () => {
  const home = (over = {}) => (
    <StoreLanding view={storeView(storeFixture(over))} storeId="s1" products={[]} categories={[]} />
  )

  it('is a section of its own with a heading, and the same large card', () => {
    render(home())
    const section = screen.getByRole('region', { name: 'New to escrow?' })
    const card = within(section).getByTestId('escrow-explainer')
    expect(card).toBeTruthy()
    expect(pictureIn(card)!.getAttribute('src')).toBe(THUMBNAIL)
    expect(playButton(section)).toBeTruthy()
    expect(videoIn(section)).toBeNull()
  })

  it('fetches nothing: no request on render, and none for the video until play is pressed', () => {
    const fetch = vi.fn()
    vi.stubGlobal('fetch', fetch)
    render(home())
    expect(videoIn(document.body)).toBeNull()
    fireEvent.click(playButton())
    expect(videoIn(document.body)!.getAttribute('src')).toBe(VIDEO)
    // The page's own data comes from its loader; the card asks the API for nothing.
    expect(fetch).not.toHaveBeenCalled()
  })

  it("points to the store's own escrow services instead of repeating them", () => {
    render(home())
    expect(screen.getByRole('link', { name: /Escrow services/ }).getAttribute('href')).toBe(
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

  it("leaves the other sections' numbers as they were", () => {
    // The card's section is un-numbered: the numbered ones (01, 02 ...) count
    // on from the first of them, as before.
    render(home())
    expect(within(screen.getByRole('region', { name: 'New to escrow?' })).queryByText(/^0\d$/)).toBeNull()
  })
})

describe('layout: the card takes its container and never makes a phone scroll sideways', () => {
  // A <video> takes the width of its file (1112px) unless told otherwise, and
  // that is how a mobile layout usually breaks. jsdom can't measure it; this
  // holds the rules that stop it.
  const source = readFileSync(resolve(process.cwd(), 'src/components/EscrowExplainerVideo.module.css'), 'utf8')
  // The rules, not the prose: a comment that says "it used to stop at 640px"
  // must not fail a test that says there is no 640px cap.
  const css = source.replace(/\/\*[\s\S]*?\*\//g, '')
  const rule = (selector: string) => {
    const m = css.match(new RegExp(`(?:^|\\n)${selector.replace('.', '\\.')}\\s*\\{([^}]*)\\}`))
    expect(m, `${selector} has a rule`).not.toBeNull()
    return m![1]!
  }

  it('has no width cap: it fills its container (the old 640px limit is gone for good)', () => {
    expect(rule('.card')).toMatch(/\bwidth:\s*100%/)
    expect(rule('.card')).toMatch(/min-width:\s*0/)
    // No max-width in pixels (or rem) anywhere in the file's rules.
    expect(css).not.toMatch(/max-width:\s*\d+(\.\d+)?(px|rem|em)/)
    expect(css).not.toMatch(/\b640px\b/)
  })

  it("takes its height from a 16:9 frame, and shows all of the picture and the video, captions included", () => {
    expect(rule('.frame')).toMatch(/aspect-ratio:\s*16\s*\/\s*9/)
    expect(rule('.frame')).toMatch(/overflow:\s*hidden/)
    // `cover` would crop the captions that are part of the frame.
    expect(rule('.thumb')).toMatch(/object-fit:\s*contain/)
    expect(rule('.video')).toMatch(/object-fit:\s*contain/)
    expect(css).not.toMatch(/object-fit:\s*cover/)
  })

  it("sizes the picture and the video from the frame, not from their files", () => {
    for (const selector of ['.thumb', '.video']) {
      expect(rule(selector), selector).toMatch(/\bwidth:\s*100%/)
      expect(rule(selector), selector).toMatch(/max-width:\s*100%/)
    }
  })

  it('sets no fixed width but the play button and the length badge', () => {
    // `width:` declarations only - not `@media (min-width: 720px)`, a breakpoint.
    const declarations = css.replace(/@media[^{]*\{/g, '{')
    const fixed = [...declarations.matchAll(/(?<![\w-])(?:min-)?width:\s*(\d+)px/g)].map((m) => Number(m[1]))
    expect(fixed.length).toBeGreaterThan(0)
    // 72px on a phone, 92px from tablets up - nothing wider.
    expect(Math.max(...fixed)).toBeLessThanOrEqual(96)
  })
})
