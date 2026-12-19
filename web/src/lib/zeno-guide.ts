// Zeno on the website (ZenoGuide.tsx):
//
// - For signed-in storefront visitors, Zeno uses the full conversational AI
//   assistant through POST /api/stores/zeno/assistant -> POST /zeno/assistant/turn.
//   The backend handles verified escrow walkthrough steps, passes open-ended
//   questions to the AI model with the active escrow context, applies fraud
//   checks, and returns contextual suggestions.
//
// - For anonymous visitors without an account, the public fixed walkthrough
//   (POST /api/stores/zeno/escrow -> POST /zeno/escrow-guide/turn) remains
//   available only as an explicitly identified basic guest guide. No model is
//   asked on that route.
//
// This file has no server-only imports: the routes and components both use it,
// and it can be tested directly.
import { type EscrowProvider, isOfficialUrl } from './escrow-providers'
import { parseRole, type TransactionRole } from './transaction-prep'

/** Authenticated conversational AI assistant route (app/api/stores/zeno/assistant/route.ts). */
export const ASSISTANT_PATH = '/api/stores/zeno/assistant'

/** Public fixed step-by-step guest walkthrough route (app/api/stores/zeno/escrow/route.ts). */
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

/** What the routes pass on: the newest of the transcript is all the server
 *  reads, each entry clipped. */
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

export interface AssistantPayload {
  message: string
  history: GuideEntry[]
  language: 'english'
  mode: 'text'
  screen_context: 'escrow_services'
}

function clean(value: unknown, limit: number): string {
  return typeof value === 'string' ? value.replace(/[\u0000-\u0008\u000b-\u001f\u007f]/g, '').trim().slice(0, limit) : ''
}

/** The body the guest walkthrough route sends the API, or null when there is nothing to say. */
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

/** The body the authenticated AI assistant route sends POST /zeno/assistant/turn,
 *  or null when there is nothing to say. Never forwards invented user ids,
 *  listing ids, or transaction details. */
export function assistantRequest(body: Record<string, unknown>): AssistantPayload | null {
  const base = guideRequest(body)
  if (!base) return null
  return {
    message: base.message,
    history: base.history,
    language: 'english',
    mode: 'text',
    screen_context: 'escrow_services',
  }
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
 *  action meant for the app, internal model metadata, or a field this site
 *  doesn't know - is dropped. */
export function guideTurn(data: unknown): GuideTurn {
  const d = (data && typeof data === 'object' ? data : {}) as Record<string, unknown>
  const suggestions = (Array.isArray(d.suggestions) ? d.suggestions : [])
    .map((s) => clean(s, 80))
    .filter(Boolean)
    .slice(0, 8)
  return { reply: clean(d.reply, 4000), suggestions, link: safeLink(d.link) }
}

/** Shapes a POST /zeno/assistant/turn response for the webstore. Keeps reply,
 *  bounded suggestions, and a validated provider link; strips mobile actions
 *  and backend metadata. */
export function assistantTurn(data: unknown): GuideTurn {
  return guideTurn(data)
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

/** The active escrow step across Zeno's replies so far: keeps the progress
 *  bar visible when Zeno answers a natural-language question mid-walkthrough. */
export function latestStep(replies: readonly string[]): GuideStep | null {
  for (let i = replies.length - 1; i >= 0; i -= 1) {
    const step = stepOf(replies[i]!)
    if (step) return step
  }
  return null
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
