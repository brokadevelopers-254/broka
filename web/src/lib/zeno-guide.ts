// Zeno on the website (ZenoGuide.tsx), in two modes:
//
//  - Signed in: BROKA's full conversational assistant, POST
//    /zeno/assistant/turn through this site's authenticated proxy
//    (/api/stores/zeno/assistant). It runs the escrow walkthrough on verified
//    rules, answers anything else with the model, and keeps the step context
//    in the history the page sends each turn.
//  - Anonymous: the fixed-step guest guide only, POST /zeno/escrow-guide/turn
//    through /api/stores/zeno/escrow. No account and no model; it says so to
//    the visitor and is offered only as an explicit alternative to signing in.
//
// STATELESS, LIKE THE APP. The page keeps the conversation and sends it with
// every turn; where the visitor is comes from Zeno's own last step in it,
// whose first line is a marker the server wrote ("Step 3 of 7 · Buying with
// ..."). The page reads the same marker to show their progress, and keeps
// the last one while a free-form answer carries no marker.
//
// This file has no server-only imports: the routes and the component both
// use it, and it can be tested directly.
import { type EscrowProvider, isOfficialUrl } from './escrow-providers'
import { parseRole, type TransactionRole } from './transaction-prep'

/** The signed-in conversational assistant's route (app/api/stores/zeno/assistant/route.ts). */
export const ASSISTANT_PATH = '/api/stores/zeno/assistant'

/** The basic guest guide's route (app/api/stores/zeno/escrow/route.ts): fixed steps, no model. */
export const GUIDE_PATH = '/api/stores/zeno/escrow'

/** What the website tells the assistant about where it is. */
export const ASSISTANT_CONTEXT = {
  language: 'english',
  mode: 'text',
  screen_context: 'escrow_services',
} as const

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
  /** Which listed provider the link opens (the directory's id), as the server wrote it; null from one that predates it. */
  providerId: string | null
  /** The side of the deal the person is on, as Zeno established it; null when not stated. */
  role: TransactionRole | null
  /** The provider's canonical domain, as the server wrote it. */
  canonicalDomain: string | null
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

/** The body a route sends the API, or null when there is nothing to say.
 *  [body.history] must be a list when present; malformed entries and roles are
 *  dropped rather than forwarded. Nothing else from the page is passed on -
 *  never a user id, listing id or transaction detail. */
export function guideRequest(body: Record<string, unknown>): { message: string; history: GuideEntry[] } | null {
  const message = clean(body.message, MESSAGE_MAX)
  if (!message) return null
  if (body.history !== undefined && !Array.isArray(body.history)) return null
  const raw = Array.isArray(body.history) ? body.history.slice(-HISTORY_KEEP) : []
  const history: GuideEntry[] = []
  for (const h of raw) {
    if (!h || typeof h !== 'object' || Array.isArray(h)) continue
    const entry = h as Record<string, unknown>
    if (entry.role !== 'user' && entry.role !== 'assistant') continue
    if (typeof entry.content !== 'string') continue
    const content = clean(entry.content, ENTRY_MAX)
    if (content) history.push({ role: entry.role, content })
  }
  return { message, history }
}

/** The signed-in assistant route's body: the conversation plus the fixed web
 *  fields (English, typed text, the escrow context). */
export function assistantRequest(body: Record<string, unknown>): {
  message: string
  history: GuideEntry[]
  language: 'english'
  mode: 'text'
  screen_context: 'escrow_services'
} | null {
  const sent = guideRequest(body)
  return sent ? { ...sent, ...ASSISTANT_CONTEXT } : null
}

// A provider's id as the directory spells it. Anything else is "no provider
// named", never a lookup key.
const PROVIDER_ID = /^[a-z][a-z0-9_]{1,39}$/
const PLAIN_DOMAIN = /^(?=.{4,253}$)(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z][a-z0-9-]{1,23}$/

/** A link the page may show: an https address on a plain host (the same
 *  shape rule as a provider's own site), never anything else the response
 *  might hold. The server only ever sends a listed service's site.
 *
 *  It also carries which provider it opens, the person's side of the deal and
 *  the provider's canonical domain. None of the three is trusted on its own:
 *  the page opens nothing from this link until resolveGuideLink has found the
 *  provider in the directory and the id, the address and the domain agree. */
function safeLink(value: unknown): GuideLink | null {
  if (!value || typeof value !== 'object') return null
  const { label, url, provider_id: id, role, canonical_domain: domain } = value as Record<string, unknown>
  if (typeof url !== 'string') return null
  let host: string
  try {
    host = new URL(url).hostname.replace(/^www\./, '')
  } catch {
    return null
  }
  const text = clean(label, 60)
  if (!text || !isOfficialUrl(url, host)) return null
  const named = typeof domain === 'string' ? domain.trim().toLowerCase() : ''
  // A canonical domain is a plain one, as a provider's is: no www, no punycode.
  const plain = PLAIN_DOMAIN.test(named) && !named.startsWith('www.') && !named.split('.').some((label) => label.startsWith('xn--'))
  return {
    label: text,
    url,
    providerId: typeof id === 'string' && PROVIDER_ID.test(id) ? id : null,
    role: parseRole(role),
    canonicalDomain: plain ? named : null,
  }
}

/** The provider a Zeno link opens, or why nothing opens. */
export type LinkResolution = { ok: true; provider: EscrowProvider } | { ok: false; message: string }

/**
 * Finds the provider [link] names among [providers] - the directory's own
 * list - and refuses unless they agree. The link is not trusted for the
 * address it carries:
 *
 *  - its provider id must be a listed provider (a link with no id, from an
 *    older server, is matched by its address instead),
 *  - the directory's canonical domain for that provider must be the one the
 *    link names, when it names one,
 *  - and the link's address must be https on that domain.
 *
 * What the page then opens is the directory's own address for the provider,
 * never a different path from the message. A refusal says why in a sentence.
 */
export function resolveGuideLink(providers: readonly EscrowProvider[], link: GuideLink): LinkResolution {
  const provider = link.providerId
    ? providers.find((p) => p.id === link.providerId)
    : providers.find((p) => isOfficialUrl(link.url, p.domain))
  if (!provider) return { ok: false, message: "That provider isn't on Broka's list, so it was not opened." }
  const named = link.canonicalDomain
  if ((named && named !== provider.domain.toLowerCase()) || !isOfficialUrl(link.url, provider.domain)) {
    return { ok: false, message: `That link doesn't match ${provider.name}'s official website, so it was not opened.` }
  }
  return { ok: true, provider }
}

/** Said when there is no directory to check a link against. */
export const CANNOT_CONFIRM =
  "Couldn't confirm that provider's official website just now, so it was not opened. Check your connection and try again."

/** The API's turn, as far as the page shows it. Anything else in it - an
 *  action meant for the app, model metadata (source, facts, model_calls,
 *  guarded), a field this site doesn't know - is dropped, so the page can
 *  never execute a mobile action or show backend internals. */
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
