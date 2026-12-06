// Zeno walking a visitor through paying with an escrow service, one step at
// a time, on the website (ZenoGuide.tsx) - the walkthrough the app's Zeno
// gives, word for word: the API writes every turn (backend
// zeno_assistant/escrow_walkthrough.py, through POST /zeno/escrow-guide/turn,
// which this site's /api/stores/zeno/escrow passes on). No account is needed
// and no model is asked: the steps are BROKA's own text, built from what
// each service publishes about itself.
//
// STATELESS, LIKE THE APP. The page keeps the conversation and sends it with
// every turn; where the visitor is comes from Zeno's own last step in it,
// whose first line is a marker the server wrote ("Step 3 of 7 · Buying with
// ..."). The page reads the same marker to show their progress.
//
// This file has no server-only imports: the route and the component both use
// it, and it can be tested directly.
import { isOfficialUrl } from './escrow-providers'

/** This site's route for one turn (app/api/stores/zeno/escrow/route.ts). */
export const GUIDE_PATH = '/api/stores/zeno/escrow'

/** What the visitor says to start - the app's own openers, each of which the
 *  server answers with the walkthrough itself. */
export const GUIDE_OPENERS = {
  buying: 'Help me pay with escrow',
  selling: 'How do I get paid through escrow?',
} as const

/** Starting on one service's own steps, as the app's "Zeno, guide me" does. */
export const payingWith = (provider: string) => `Walk me through paying with ${provider}`
export const paidThrough = (provider: string) => `How do I get paid through ${provider}?`

/** The walkthrough's last chip. The app's Zeno opens its escrow services
 *  screen for it; here it is the way back to the list on the page. */
export const SEE_SERVICES = 'See escrow services'

/** What the route passes on: the newest of the transcript is all the server
 *  reads (it looks at Zeno's last few messages), each entry clipped. */
const HISTORY_KEEP = 12
const ENTRY_MAX = 2000
const MESSAGE_MAX = 1000

export interface GuideLink {
  label: string
  url: string
}

export interface GuideTurn {
  reply: string
  suggestions: string[]
  /** The service's own site, on the step that opens it. */
  link: GuideLink | null
}

export interface GuideEntry {
  role: 'user' | 'assistant'
  content: string
}

export interface GuideStep {
  /** 1-based, as the marker says it. */
  number: number
  total: number
  role: 'buying' | 'selling'
  provider: string
}

function clean(value: unknown, limit: number): string {
  return typeof value === 'string' ? value.replace(/[\u0000-\u0008\u000b-\u001f\u007f]/g, '').trim().slice(0, limit) : ''
}

/** The body the route sends the API, or null when there is nothing to say. */
export function guideRequest(body: Record<string, unknown>): { message: string; history: GuideEntry[] } | null {
  const message = clean(body.message, MESSAGE_MAX)
  if (!message) return null
  const raw = Array.isArray(body.history) ? body.history.slice(-HISTORY_KEEP) : []
  const history: GuideEntry[] = []
  for (const h of raw) {
    if (!h || typeof h !== 'object') continue
    const entry = h as Record<string, unknown>
    const content = clean(entry.content, ENTRY_MAX)
    if (content) history.push({ role: entry.role === 'user' ? 'user' : 'assistant', content })
  }
  return { message, history }
}

/** A link the page may show: an https address on a plain host (the same
 *  shape rule as a provider's own site), never anything else the response
 *  might hold. The server only ever sends a listed service's site. */
function safeLink(value: unknown): GuideLink | null {
  if (!value || typeof value !== 'object') return null
  const { label, url } = value as Record<string, unknown>
  if (typeof url !== 'string') return null
  let host: string
  try {
    host = new URL(url).hostname.replace(/^www\./, '')
  } catch {
    return null
  }
  const text = clean(label, 60)
  return text && isOfficialUrl(url, host) ? { label: text, url } : null
}

/** The API's turn, as far as the page shows it. Anything else in it - an
 *  action meant for the app, a field this site doesn't know - is dropped. */
export function guideTurn(data: unknown): GuideTurn {
  const d = (data && typeof data === 'object' ? data : {}) as Record<string, unknown>
  const suggestions = (Array.isArray(d.suggestions) ? d.suggestions : [])
    .map((s) => clean(s, 80))
    .filter(Boolean)
    .slice(0, 8)
  return { reply: clean(d.reply, 4000), suggestions, link: safeLink(d.link) }
}

const STEP = /^Step (\d+) of (\d+) [·-] (Buying|Selling) with (.+?)\s*$/

/** The step a reply is on, from the marker on its first line - or null. */
export function stepOf(reply: string): GuideStep | null {
  const m = STEP.exec(reply.split('\n', 1)[0] ?? '')
  if (!m) return null
  const number = Number(m[1])
  const total = Number(m[2])
  if (!(number >= 1 && total >= number && total <= 20)) return null
  return { number, total, role: m[3] === 'Selling' ? 'selling' : 'buying', provider: m[4]! }
}

export type ReplyBlock =
  | { kind: 'step'; text: string }
  | { kind: 'text'; lead: string | null; text: string }
  | { kind: 'list'; items: string[] }

/**
 * A reply as the page draws it: the step marker as a label, paragraphs, and
 * "•" lines as a list. The paragraph after a marker is the step itself,
 * "Open it yourself: Go to ...", so its title is set apart, as the app's
 * rules lead with their point.
 */
export function replyBlocks(reply: string): ReplyBlock[] {
  const out: ReplyBlock[] = []
  let afterStep = false
  for (const para of reply.split(/\n{2,}/)) {
    const lines = para.split('\n').map((l) => l.trim()).filter(Boolean)
    if (lines.length === 0) continue
    if (out.length === 0 && STEP.test(lines[0]!)) {
      out.push({ kind: 'step', text: lines[0]! })
      afterStep = true
      if (lines.length > 1) out.push({ kind: 'text', lead: null, text: lines.slice(1).join(' ') })
      continue
    }
    const bullets = lines.filter((l) => l.startsWith('•'))
    const plain = lines.filter((l) => !l.startsWith('•'))
    if (plain.length) {
      const text = plain.join(' ')
      const colon = afterStep ? text.indexOf(': ') : -1
      out.push(
        colon > 0 && colon <= 60
          ? { kind: 'text', lead: text.slice(0, colon + 1), text: text.slice(colon + 2) }
          : { kind: 'text', lead: null, text },
      )
    }
    if (bullets.length) out.push({ kind: 'list', items: bullets.map((b) => b.replace(/^•\s*/, '')) })
    afterStep = false
  }
  return out
}
