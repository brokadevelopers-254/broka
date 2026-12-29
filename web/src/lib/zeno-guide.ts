// Zeno on the website (ZenoGuide.tsx):
//
// - For signed-in storefront visitors, Zeno uses the full conversational AI
//   assistant through POST /api/stores/zeno/assistant -> POST /zeno/assistant/turn.
//   The backend handles verified escrow walkthrough steps, passes open-ended
//   questions to the AI model with the active escrow context, applies fraud
//   checks, and returns contextual suggestions.
//
// - For anonymous visitors without an account, the public route
//   (POST /api/stores/zeno/escrow -> POST /zeno/escrow-guide/turn) runs either
//   the existing fixed walkthrough (no guide_context) or, when guide_context
//   names the visual-guide provider, the existing visual-guide engine with
//   model_service=None: real visual cards from the manifest's verified R2
//   references, never an unauthenticated model call. Other providers keep
//   their own walkthrough and never receive Kenya Escrow illustrations.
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

/** What Zeno says when an escrow entry point opened without a provider: ask
 *  which service, never assume Kenya Escrow (and never auto-send the old
 *  text-only walkthrough opener). */
export const PROVIDER_SELECTION_TEXT =
  'Which escrow service would you like guidance for? Pick one below, or tell me its name. ' +
  'I only show reference screenshots for a service whose visual guide is verified, and I never pick one for you.'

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
  /** Kenya Escrow visual guidance card state, when the backend's visual guide answered this turn. */
  visualGuide?: VisualGuide
  /** Open orders to pick from when the visual guide needs a deal to guide
   *  through and this visitor has not sent one (backend assistant_turn
   *  channel "web": the OPEN_ORDER action). Each opens that order's page,
   *  where its own Zeno guide has the deal in front of it. */
  orderChoices?: OrderChoice[]
}

/** One open store order Zeno may guide the signed-in visitor through: what it
 *  is for and where, never the buyer's address, phone or note. */
export interface OrderChoice {
  orderId: string
  reference: string
  item: string
  storeName: string
  role: 'buyer' | 'seller'
  statusLabel: string
}

export interface VisualGuideControl {
  id: string
  label: string
  message: string
}

export interface VisualGuideAsset {
  id: string
  url: string
  title: string
  caption: string
  purpose: string
  stage: string
  transactionType: string
  width: number
  height: number
  lookFor: string[]
  nextAction: string
  warnings: string[]
}

export interface VisualGuide {
  providerId: string
  providerName: string
  website: string
  stage: string
  stageIndex: number
  stageCount: number
  stageLabel: string
  transactionType: string | null
  controls: VisualGuideControl[]
  /** Null on a follow-up about a picture already shown (image dedup). */
  asset: VisualGuideAsset | null
}

/** Public, non-sensitive deal hints the web storefront may attach to guide_context.
 *  Never carries counterparty phone/email/typed name from "Prepare your deal":
 *  TransactionPrep promises those stay in that dialog and are never sent to BROKA. */
export interface VisualDealInput {
  itemDescription?: string | null
  agreedAmount?: number | null
  currency?: string | null
  role?: 'buyer' | 'seller' | 'buying' | 'selling' | null
}

export interface VisualGuideContext {
  provider_id: 'kenya_escrow'
  visual_guide: true
  active: true
  stage?: string
  transaction_type?: 'product' | 'service'
  shown_asset_ids: string[]
  deal?: Record<string, string | number>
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
  /** The web storefront: when the visual guide has no deal to guide through
   *  yet, the backend asks about this visitor's open store orders. */
  channel: 'web'
  guide_context?: VisualGuideContext
}

// Visual guide (Stage 2 on mobile, mirrored here): only providers with a verified
// manifest may run it. Today that is Kenya Escrow alone; Kelele and others keep
// their existing walkthrough and never receive its screenshots.
const VISUAL_PROVIDER_ID = 'kenya_escrow' as const
const VISUAL_STAGES = new Set(['provider_intro', 'transaction_details', 'payment_details'])
const VISUAL_ASSET_IDS = new Set([
  'ke_homepage',
  'ke_product_details',
  'ke_service_details',
  'ke_payment_details',
])
const MEDIA_HOST = 'media.broka.co.ke'

/** True when a directory provider id names the visual guide's manifest provider
 *  (directory "kenyaescrow" or manifest "kenya_escrow") - never Kelele, Escrow
 *  Kenya or any unlisted provider. Checked by id, never by typing a provider
 *  domain into this file: the directory from the API is the only source of
 *  provider names, domains and websites (components.test.tsx list guard). */
export function supportsKenyaEscrowVisualGuide(id?: string | null): boolean {
  const normId = (id ?? '').trim().toLowerCase().replace(/-/g, '_')
  return normId === 'kenyaescrow' || normId === VISUAL_PROVIDER_ID
}

export function canonicalVisualProviderId(raw: string): string {
  const k = raw.trim().toLowerCase().replace(/-/g, '_')
  return k === 'kenyaescrow' ? VISUAL_PROVIDER_ID : k
}

/** One activation shape behind every web escrow Zeno entry point (main box,
 *  order chooser, locked provider, per-provider button, provider picker).
 *  Provider selection is what decides provider_id and whether the visual
 *  engine is used - a missing provider never defaults to Kenya Escrow. */
export interface EscrowGuideActivation {
  /** Canonical provider id ('kenya_escrow', 'kelele', ...), or null when not chosen. */
  providerId: string | null
  providerName: string
  /** True only when the chosen provider has a verified visual-guide manifest. */
  usesVisualGuide: boolean
  /** True when no provider was supplied: Zeno must establish it first. */
  needsProviderSelection: boolean
  /** First message sent to Zeno once a provider is known (empty while picking). */
  opener: string
}

export function escrowGuideActivation(opts: {
  providerId?: string | null
  providerName?: string | null
  /** Prompt supplied by the host for a specific provider, used when a name isn't given. */
  prompt?: string | null
  role?: VisualDealInput['role']
}): EscrowGuideActivation {
  const rawId = (opts.providerId ?? '').trim()
  const name = (opts.providerName ?? '').trim()
  if (!rawId) {
    return {
      providerId: null,
      providerName: '',
      usesVisualGuide: false,
      needsProviderSelection: true,
      opener: '',
    }
  }
  if (supportsKenyaEscrowVisualGuide(rawId)) {
    return {
      providerId: VISUAL_PROVIDER_ID,
      providerName: name || 'Kenya Escrow',
      usesVisualGuide: true,
      needsProviderSelection: false,
      opener: 'Guide me through Kenya Escrow',
    }
  }
  const pid = canonicalVisualProviderId(rawId)
  const label = name || rawId
  const seller = opts.role === 'seller' || opts.role === 'selling'
  return {
    providerId: pid,
    providerName: label,
    usesVisualGuide: false,
    needsProviderSelection: false,
    opener: opts.prompt?.trim() || (seller ? paidThrough(label) : payingWith(label)),
  }
}

/** Matches a free-text reply to one listed provider when the user types the
 *  provider's name instead of tapping a chip. Null when nothing (or more than
 *  one service) matches, so Zeno asks again rather than guessing. */
export function matchProviderChoice<T extends { id: string; name: string }>(
  text: string,
  options: readonly T[],
): T | null {
  const norm = text.trim().toLowerCase()
  if (!norm) return null
  const exact = options.filter(
    (o) => o.name.trim().toLowerCase() === norm || o.id.trim().toLowerCase() === norm,
  )
  if (exact.length === 1) return exact[0]!
  const words = norm.replace(/[^a-z0-9\s]/g, ' ').split(/\s+/).filter(Boolean)
  if (words.length > 6) return null
  const named = options.filter((o) => {
    const n = o.name.trim().toLowerCase()
    return n.length > 2 && new RegExp(`\\b${n.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')}\\b`).test(norm)
  })
  return named.length === 1 ? named[0]! : null
}

/** Reference images are rendered only from BROKA's R2 media host over https,
 *  with no credentials, port, query or fragment - never a URL from model prose
 *  or an arbitrary caller. */
export function isTrustedVisualImageUrl(value: unknown): value is string {
  if (typeof value !== 'string' || !value.trim()) return false
  let u: URL
  try {
    u = new URL(value.trim())
  } catch {
    return false
  }
  return (
    u.protocol === 'https:' &&
    u.hostname.toLowerCase() === MEDIA_HOST &&
    u.port === '' &&
    u.username === '' &&
    u.password === '' &&
    u.search === '' &&
    u.hash === '' &&
    u.pathname.startsWith('/img/escrow_guides/')
  )
}

function cleanList(value: unknown, maxItems: number, maxLen: number): string[] {
  if (!Array.isArray(value)) return []
  const out: string[] = []
  for (const item of value.slice(0, maxItems)) {
    const t = clean(item, maxLen)
    if (t) out.push(t)
  }
  return out
}

function parseVisualAsset(raw: unknown): VisualGuideAsset | null {
  if (!raw || typeof raw !== 'object') return null
  const d = raw as Record<string, unknown>
  const id = typeof d.id === 'string' ? d.id : ''
  if (!VISUAL_ASSET_IDS.has(id) || !isTrustedVisualImageUrl(d.url)) return null
  const num = (v: unknown, fallback: number) =>
    typeof v === 'number' && Number.isFinite(v) && v >= 50 && v <= 4000 ? Math.round(v) : fallback
  return {
    id,
    url: d.url.trim(),
    title: clean(d.title, 140) || 'Reference screen',
    caption: clean(d.caption, 300),
    purpose: clean(d.purpose, 120),
    stage: clean(d.stage, 40),
    transactionType: d.transaction_type === 'product' || d.transaction_type === 'service' || d.transaction_type === 'all'
      ? d.transaction_type
      : (typeof d.transactionType === 'string' ? d.transactionType : 'all'),
    width: num(d.width, 1000),
    height: num(d.height, 1500),
    lookFor: cleanList(d.look_for ?? d.lookFor, 8, 500),
    nextAction: clean(d.next_action ?? d.nextAction, 600),
    warnings: cleanList(d.warnings, 5, 700),
  }
}

/** Parses the backend's `visual_guide` object. Rejects nothing whole except a
 *  missing provider/stage; an untrusted or unknown image URL drops just the
 *  picture, leaving the text guidance and controls intact. */
export function parseVisualGuide(raw: unknown): VisualGuide | null {
  if (!raw || typeof raw !== 'object') return null
  const d = raw as Record<string, unknown>
  const pid = typeof d.provider_id === 'string' ? d.provider_id : (typeof d.providerId === 'string' ? d.providerId : '')
  const stage = typeof d.stage === 'string' ? d.stage : ''
  if (!pid || !stage) return null
  const controls: VisualGuideControl[] = []
  if (Array.isArray(d.controls)) {
    for (const c of d.controls.slice(0, 8)) {
      if (!c || typeof c !== 'object') continue
      const r = c as Record<string, unknown>
      const label = clean(r.label, 40)
      const message = clean(r.message, 80)
      if (!label || !message) continue
      controls.push({ id: clean(r.id, 32) || label.toLowerCase(), label, message })
    }
  }
  const txRaw = d.transaction_type ?? d.transactionType
  const intIn = (v: unknown, min: number, max: number, fallback: number) =>
    typeof v === 'number' && Number.isInteger(v) && v >= min && v <= max ? v : fallback
  return {
    providerId: canonicalVisualProviderId(pid),
    providerName: clean(d.provider_name ?? d.providerName, 80) || 'Kenya Escrow',
    website: clean(d.website, 200),
    stage,
    stageIndex: intIn(d.stage_index ?? d.stageIndex, 0, 20, 0),
    stageCount: intIn(d.stage_count ?? d.stageCount, 1, 20, 3),
    stageLabel: clean(d.stage_label ?? d.stageLabel, 80) || stage,
    transactionType: txRaw === 'product' || txRaw === 'service' ? txRaw : null,
    controls,
    asset: parseVisualAsset(d.asset),
  }
}

/** Strip phone numbers, emails and contact links that a user may have typed
 *  into an item description, matching backend clean_guide_context and Flutter
 *  _visualGuideContext so no contact details reach the guide prompt. */
export function redactGuideContactDetails(value: string): string {
  return value
    .replace(/[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}/g, ' ')
    .replace(/(?:https?:\/\/|www\.|wa\.me\/)\S+/gi, ' ')
    .replace(/(?<!\d)(?:\+?254[\s-]?|0)[17](?:[\s-]?\d){8}(?!\d)|\b\d{9,12}\b/g, ' ')
    .replace(/\s+/g, ' ')
    .trim()
}

function dealFields(raw: unknown): Record<string, string | number> | undefined {
  if (!raw || typeof raw !== 'object') return undefined
  const d = raw as Record<string, unknown>
  const deal: Record<string, string | number> = {}
  const item = clean(redactGuideContactDetails(typeof (d.item_description ?? d.item) === 'string' ? String(d.item_description ?? d.item) : ''), 220)
  if (item) deal.item_description = item
  const currency = clean(d.currency, 8)
  if (currency) deal.currency = currency
  const rawRole = d.role
  if (rawRole === 'buyer' || rawRole === 'buying') deal.role = 'buyer'
  if (rawRole === 'seller' || rawRole === 'selling') deal.role = 'seller'
  const amt = d.agreed_amount ?? d.amount
  if (typeof amt === 'number' && Number.isFinite(amt) && amt > 0 && amt < 1e12) deal.agreed_amount = amt
  return Object.keys(deal).length ? deal : undefined
}

/** Browser -> Next.js proxy whitelist for guide_context: closed vocabularies
 *  for provider/stage/type/asset ids, and only public, non-sensitive deal fields.
 *  Unknown keys (and counterparty names/phones typed into "Prepare your deal")
 *  are never forwarded to the model prompt. */
export function cleanGuideContext(raw: unknown): VisualGuideContext | null {
  if (!raw || typeof raw !== 'object') return null
  const d = raw as Record<string, unknown>
  if (d.active === false || d.visual_guide === false) return null
  const pid = typeof d.provider_id === 'string' ? d.provider_id : ''
  if (!supportsKenyaEscrowVisualGuide(pid)) return null
  const shown = Array.isArray(d.shown_asset_ids)
    ? [...new Set(d.shown_asset_ids.filter((x): x is string => typeof x === 'string' && VISUAL_ASSET_IDS.has(x)))].slice(-16)
    : []
  const out: VisualGuideContext = {
    provider_id: VISUAL_PROVIDER_ID,
    visual_guide: true,
    active: true,
    shown_asset_ids: shown,
  }
  if (typeof d.stage === 'string' && VISUAL_STAGES.has(d.stage)) out.stage = d.stage
  if (d.transaction_type === 'product' || d.transaction_type === 'service') out.transaction_type = d.transaction_type
  const deal = dealFields(d.deal)
  if (deal) out.deal = deal
  return out
}

/** Mirrors Flutter's _visualGuideContext (zeno_screen.dart): keeps the last
 *  server-confirmed stage and transaction type on every follow-up so free-text
 *  questions don't drop out of the visual guide or lose product/service choice. */
export function buildVisualGuideContext(opts: {
  providerId?: string | null
  last?: VisualGuide | null
  shownIds?: readonly string[]
  transactionType?: 'product' | 'service' | null
  deal?: VisualDealInput | null
}): VisualGuideContext | null {
  const basePid = opts.providerId && supportsKenyaEscrowVisualGuide(opts.providerId)
    ? canonicalVisualProviderId(opts.providerId)
    : null
  const lastPid = opts.last && supportsKenyaEscrowVisualGuide(opts.last.providerId) ? opts.last.providerId : null
  const pid = lastPid || basePid
  if (!pid || !supportsKenyaEscrowVisualGuide(pid)) return null
  const stage = opts.last?.stage && VISUAL_STAGES.has(opts.last.stage) ? opts.last.stage : undefined
  const txRaw = opts.last?.transactionType ?? opts.transactionType
  const tx = txRaw === 'product' || txRaw === 'service' ? txRaw : undefined
  const shownIds = (opts.shownIds ?? []).filter((id) => VISUAL_ASSET_IDS.has(id)).slice(-16)
  const deal: Record<string, string | number> = {}
  if (opts.deal) {
    const item = clean(redactGuideContactDetails(opts.deal.itemDescription ?? ''), 220)
    if (item) deal.item_description = item
    const cur = clean(opts.deal.currency, 8)
    if (cur) deal.currency = cur
    const r = opts.deal.role
    if (r === 'buyer' || r === 'buying') deal.role = 'buyer'
    if (r === 'seller' || r === 'selling') deal.role = 'seller'
    const amt = opts.deal.agreedAmount
    if (typeof amt === 'number' && Number.isFinite(amt) && amt > 0 && amt < 1e12) deal.agreed_amount = amt
  }
  return {
    provider_id: VISUAL_PROVIDER_ID,
    visual_guide: true,
    active: true,
    ...(stage ? { stage } : {}),
    ...(tx ? { transaction_type: tx } : {}),
    shown_asset_ids: shownIds,
    ...(Object.keys(deal).length ? { deal } : {}),
  }
}

/** Asset ids to report as shown after a reply, de-duplicating consecutive repeats. */
export function nextShownAssetIds(current: readonly string[], guide: VisualGuide): string[] {
  const aid = guide.asset?.id
  if (!aid) return [...current]
  const last = current[current.length - 1]
  return last === aid ? [...current] : [...current, aid].slice(-16)
}

function clean(value: unknown, limit: number): string {
  return typeof value === 'string' ? value.replace(/[\u0000-\u0008\u000b-\u001f\u007f]/g, '').trim().slice(0, limit) : ''
}

/** The body the public guest route sends the API, or null when there is
 *  nothing to say. Only whitelisted guide_context for a verified visual-guide
 *  provider is forwarded; without it the route stays on the fixed walkthrough. */
export function guideRequest(
  body: Record<string, unknown>,
): { message: string; history: GuideEntry[]; guide_context?: VisualGuideContext } | null {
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
  const guideContext = cleanGuideContext(body.guide_context)
  return { message, history, ...(guideContext ? { guide_context: guideContext } : {}) }
}

/** The body the authenticated AI assistant route sends POST /zeno/assistant/turn,
 *  or null when there is nothing to say. Never forwards invented user ids,
 *  listing ids, or transaction details. */
export function assistantRequest(body: Record<string, unknown>): AssistantPayload | null {
  const base = guideRequest(body)
  if (!base) return null
  const guideContext = cleanGuideContext(body.guide_context)
  return {
    message: base.message,
    history: base.history,
    language: 'english',
    mode: 'text',
    screen_context: 'escrow_services',
    channel: 'web',
    ...(guideContext ? { guide_context: guideContext } : {}),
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
  const raw = value as Record<string, unknown>
  // Accept both the API's snake_case and an already-shaped turn's camelCase:
  // ZenoGuide parses webFetch results too, so a second pass must be lossless.
  const id = raw.provider_id ?? raw.providerId
  const domain = raw.canonical_domain ?? raw.canonicalDomain
  const { label, url, role } = raw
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
  const visualGuide = parseVisualGuide(d.visual_guide ?? d.visualGuide)
  return {
    reply: clean(d.reply, 4000),
    suggestions,
    link: safeLink(d.link),
    ...(visualGuide ? { visualGuide } : {}),
  }
}

/** Shapes a POST /zeno/assistant/turn response for the webstore. Keeps reply,
 *  bounded suggestions, a validated provider link, the visual guide and the
 *  open-order choices of the deal gate; strips mobile actions and backend
 *  metadata. */
export function assistantTurn(data: unknown): GuideTurn {
  const base = guideTurn(data)
  const d = (data && typeof data === 'object' ? data : {}) as Record<string, unknown>
  const action = d.action && typeof d.action === 'object' ? (d.action as Record<string, unknown>) : null
  // Raw API shape (action.order_choices) or an already-shaped turn (orderChoices):
  // ZenoGuide parses webFetch results too, so a second pass must be lossless.
  const raw = action && action.type === 'OPEN_ORDER' ? action.order_choices : d.orderChoices
  const orderChoices = parseOrderChoices(raw)
  return orderChoices.length ? { ...base, orderChoices } : base
}

const ORDER_ID = /^[A-Za-z0-9_-]{1,64}$/

function parseOrderChoices(raw: unknown): OrderChoice[] {
  if (!Array.isArray(raw)) return []
  const out: OrderChoice[] = []
  for (const c of raw) {
    if (out.length === 4) break
    if (!c || typeof c !== 'object') continue
    const d = c as Record<string, unknown>
    const idRaw = d.order_id ?? d.orderId
    const id = typeof idRaw === 'string' ? idRaw.trim() : ''
    const role = d.role === 'seller' ? 'seller' : d.role === 'buyer' ? 'buyer' : null
    if (!ORDER_ID.test(id) || !role) continue
    out.push({
      orderId: id,
      reference: clean(d.reference, 24),
      item: clean(d.item, 120),
      storeName: clean(d.store_name ?? d.storeName, 80),
      role,
      statusLabel: clean(d.status_label ?? d.statusLabel, 60),
    })
  }
  return out
}

/** What an order-choice chip says: what the order is for and where. */
export function orderChoiceLabel(c: OrderChoice): string {
  const parts = [c.item, c.storeName].filter(Boolean)
  return parts.length ? parts.join(' · ') : c.reference || 'Your order'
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
