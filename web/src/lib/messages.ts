// A conversation with a store as the website draws it: the messages in
// days, consecutive ones from the same side within a few minutes drawn as
// one turn with one time under it, and - for a message that could not be
// sent - what to tell the buyer and whether sending it again is safe.
//
// Times are Kenya time on a 24-hour clock, as everywhere on the storefront
// (lib/orders.ts formatWhen), whatever the visitor's own clock is set to.

export type Side = 'buyer' | 'seller'

/** One message of the thread, as /api/stores/[id]/enquiries returns it. */
export interface ThreadMessage {
  id: string | null
  role: Side
  content: string
  /** text, order_request, image, voice, audio, file - media is shown as a mention. */
  kind: string
  /** For order_request messages: the order this summary bubble opens as a live card. */
  store_order_id?: string | null
  created_at: string | null
  /** The id the buyer's browser gave its own message when it sent it. */
  client_msg_id?: string | null
  /** Read receipt from the API when available; never guessed locally. */
  read_at?: string | null
  is_read?: boolean
}

/** The shortest question the API takes (stores/{id}/enquiries: ENQUIRY_EMPTY). */
export const MIN_MESSAGE_LENGTH = 2
export const MAX_MESSAGE_LENGTH = 2000

/** Messages from one side this close together read as one turn. */
export const TURN_GAP_MS = 5 * 60_000

const ZONE = 'Africa/Nairobi'
const dayParts = new Intl.DateTimeFormat('en-GB', { timeZone: ZONE, year: 'numeric', month: '2-digit', day: '2-digit' })
const clock = new Intl.DateTimeFormat('en-GB', { timeZone: ZONE, hour: '2-digit', minute: '2-digit', hourCycle: 'h23' })
const weekdayDayMonth = new Intl.DateTimeFormat('en-GB', { timeZone: ZONE, weekday: 'short', day: 'numeric', month: 'short' })
const dayMonth = new Intl.DateTimeFormat('en-GB', { timeZone: ZONE, day: 'numeric', month: 'short' })
const dayMonthYear = new Intl.DateTimeFormat('en-GB', { timeZone: ZONE, day: 'numeric', month: 'short', year: 'numeric' })
const weekday = new Intl.DateTimeFormat('en-GB', { timeZone: ZONE, weekday: 'short' })

function toDate(iso: string | null | undefined): Date | null {
  if (!iso) return null
  const d = new Date(iso)
  return Number.isNaN(d.getTime()) ? null : d
}

/** "2026-11-17": the day in Kenya, comparable as a string. */
export function dayKey(d: Date): string {
  const parts = Object.fromEntries(dayParts.formatToParts(d).map((p) => [p.type, p.value]))
  return `${parts.year}-${parts.month}-${parts.day}`
}

const DAY_MS = 86_400_000

/** "14:05" */
export function timeLabel(iso: string | null | undefined): string {
  const d = toDate(iso)
  return d ? clock.format(d) : ''
}

/** A day's heading in the thread: "Today", "Yesterday", "Mon 16 Nov", "16 Nov 2025". */
export function dayLabel(iso: string | null | undefined, now: Date = new Date()): string {
  const d = toDate(iso)
  if (!d) return ''
  const key = dayKey(d)
  if (key === dayKey(now)) return 'Today'
  // Kenya keeps no summer time: a day is always 24 hours there.
  if (key === dayKey(new Date(now.getTime() - DAY_MS))) return 'Yesterday'
  return key.slice(0, 4) === dayKey(now).slice(0, 4) ? weekdayDayMonth.format(d) : dayMonthYear.format(d)
}

/** When a conversation last moved, for a list: "14:05", "Yesterday", "Mon", "12 Nov", "12 Nov 2025". */
export function listTime(iso: string | null | undefined, now: Date = new Date()): string {
  const d = toDate(iso)
  if (!d) return ''
  const label = dayLabel(iso, now)
  if (label === 'Today') return clock.format(d)
  if (label === 'Yesterday') return label
  const age = now.getTime() - d.getTime()
  if (age >= 0 && age < 6 * DAY_MS) return weekday.format(d)
  return dayKey(d).slice(0, 4) === dayKey(now).slice(0, 4) ? dayMonth.format(d) : dayMonthYear.format(d)
}

/** What the website shows for a message it cannot show itself. */
export function mention(kind: string): string | null {
  if (kind === 'text' || kind === 'order_request') return null
  if (kind === 'image') return '📷 A photo - open the BROKA app to see it.'
  return '🎙️ A voice note or file - open the BROKA app.'
}

export interface Turn<M extends ThreadMessage = ThreadMessage> {
  key: string
  role: Side
  messages: M[]
  /** The last message's time: the time shown under the turn. */
  at: string | null
}

export interface Day<M extends ThreadMessage = ThreadMessage> {
  key: string
  label: string
  turns: Turn<M>[]
}

/**
 * The thread in days and turns. Messages keep their order; a message with
 * no time (never from the API, but possible) stays in the day before it.
 */
export function daysOf<M extends ThreadMessage>(messages: readonly M[], now: Date = new Date()): Day<M>[] {
  const days: Day<M>[] = []
  let lastTime: number | null = null
  messages.forEach((m, i) => {
    const d = toDate(m.created_at)
    const key = d ? dayKey(d) : days.at(-1)?.key ?? dayKey(now)
    let day = days.at(-1)
    if (!day || day.key !== key) {
      day = { key, label: d ? dayLabel(m.created_at, now) : 'Today', turns: [] }
      days.push(day)
      lastTime = null
    }
    const turn = day.turns.at(-1)
    const t = d?.getTime() ?? null
    const close = turn && turn.role === m.role && (t === null || lastTime === null || t - lastTime <= TURN_GAP_MS)
    if (turn && close) {
      turn.messages.push(m)
      if (m.created_at) turn.at = m.created_at
    } else {
      day.turns.push({ key: `${key}-${m.id ?? m.client_msg_id ?? i}`, role: m.role, messages: [m], at: m.created_at })
    }
    if (t !== null) lastTime = t
  })
  return days
}

/**
 * One step of one of the buyer's orders with the store, shown between the
 * messages of their conversation (backend GET /orders/timeline): the
 * acceptance, changes, dispatch, completion - in the viewer's own words.
 */
export interface OrderStep {
  id: string
  order_id: string
  reference: string
  kind: string
  label: string
  created_at: string | null
}

export type TimelineEntry<M extends ThreadMessage = ThreadMessage> =
  | { type: 'turn'; key: string; turn: Turn<M> }
  | { type: 'step'; key: string; step: OrderStep }

export interface TimelineDay<M extends ThreadMessage = ThreadMessage> {
  key: string
  label: string
  entries: TimelineEntry<M>[]
}

/**
 * The thread in days, with the order steps in their places between the
 * turns (daysOf's turns, split where a step falls inside one). A message
 * with no time yet - one still being sent - is the newest of all.
 */
export function timelineOf<M extends ThreadMessage>(
  messages: readonly M[],
  steps: readonly OrderStep[] = [],
  now: Date = new Date(),
): TimelineDay<M>[] {
  const ordered = [...steps]
    .filter((s) => toDate(s.created_at))
    .sort((a, b) => toDate(a.created_at)!.getTime() - toDate(b.created_at)!.getTime())
  const days: TimelineDay<M>[] = []
  let turn: Turn<M> | null = null
  let lastTime: number | null = null
  let next = 0

  const dayFor = (d: Date | null) => {
    const key = d ? dayKey(d) : days.at(-1)?.key ?? dayKey(now)
    let day = days.at(-1)
    if (!day || day.key !== key) {
      day = { key, label: d ? dayLabel(d.toISOString(), now) : 'Today', entries: [] }
      days.push(day)
      turn = null
      lastTime = null
    }
    return day
  }
  const placeStepsBefore = (limit: number) => {
    while (next < ordered.length && toDate(ordered[next]!.created_at)!.getTime() <= limit) {
      const step = ordered[next++]!
      dayFor(toDate(step.created_at)).entries.push({ type: 'step', key: `step-${step.id}`, step })
      // A step ends the turn around it: the next message starts a new one.
      turn = null
    }
  }

  messages.forEach((m, i) => {
    const d = toDate(m.created_at)
    placeStepsBefore(d ? d.getTime() : Number.POSITIVE_INFINITY)
    const day = dayFor(d)
    const t = d?.getTime() ?? null
    const current = turn as Turn<M> | null
    // An order card gets its own turn, never merged into or out of a text turn.
    const close =
      current &&
      current.role === m.role &&
      m.kind !== 'order_request' &&
      !current.messages.some((x) => x.kind === 'order_request') &&
      (t === null || lastTime === null || t - lastTime <= TURN_GAP_MS)
    if (current && close) {
      current.messages.push(m)
      if (m.created_at) current.at = m.created_at
    } else {
      const fresh: Turn<M> = { key: `${day.key}-${m.id ?? m.client_msg_id ?? i}`, role: m.role, messages: [m], at: m.created_at }
      day.entries.push({ type: 'turn', key: fresh.key, turn: fresh })
      turn = fresh
    }
    if (t !== null) lastTime = t
  })
  placeStepsBefore(Number.POSITIVE_INFINITY)
  return days
}

export type GroupedTimelineEntry<M extends ThreadMessage = ThreadMessage> =
  | { type: 'turn'; key: string; turn: Turn<M> }
  | { type: 'steps'; key: string; steps: OrderStep[] }

/**
 * Consecutive steps of the SAME order, with no buyer/store message between
 * them, draw as one timeline card (the order reference once, its status steps
 * in a list inside) instead of repeating the whole order number on a big card
 * five times in a row. Steps of another order, or steps separated by a
 * message, still break the group so the order of events stays honest.
 */
export function groupTimelineEntries<M extends ThreadMessage>(
  entries: readonly TimelineEntry<M>[],
): GroupedTimelineEntry<M>[] {
  const out: GroupedTimelineEntry<M>[] = []
  for (const entry of entries) {
    if (entry.type === 'turn') {
      out.push(entry)
      continue
    }
    const prev = out.at(-1)
    if (prev && prev.type === 'steps' && prev.steps[0]!.order_id === entry.step.order_id) {
      prev.steps.push(entry.step)
    } else {
      out.push({ type: 'steps', key: `steps-${entry.step.id}`, steps: [entry.step] })
    }
  }
  return out
}

export interface SendFailure {
  /** What the buyer reads under the message. */
  message: string
  /**
   * Whether sending it again is safe and might work: the same id goes
   * again, and the chat engine answers a repeat with the message it already
   * stored, so a retry can never post the question twice. A refusal (the
   * store is closed, the product is not the store's) would only be refused
   * again: the buyer edits it instead.
   */
  retryable: boolean
}

/** Why a message did not go, in the buyer's words, from the storefront API's answer. */
export function sendFailure(status: number, error: { code?: string; message?: string }): SendFailure {
  if (status === 0) {
    return { message: "Not sent - couldn't reach BROKA. Check your connection, then try again.", retryable: true }
  }
  if (status === 429 || error.code === 'RATE_LIMITED') {
    // The API's own words here name its limiter ("Too many store_enquiry
    // attempts. Limit: 12 per 600s.") - true, but not for a buyer.
    return {
      message: "Not sent - you've sent several messages in a short time. Wait a few minutes, then try again.",
      retryable: true,
    }
  }
  if (status === 401) return { message: 'Not sent - you were signed out. Sign in again to send it.', retryable: false }
  if (status >= 500) return { message: "Not sent - BROKA couldn't take it just now. Try again in a moment.", retryable: true }
  return { message: error.message ? `Not sent - ${error.message}` : 'Not sent.', retryable: false }
}

export type OrderStepTone = 'info' | 'good' | 'active' | 'warn' | 'bad'
export type OrderStepIcon = 'receipt' | 'check' | 'clock' | 'bag' | 'truck' | 'alert' | 'close'

/** Visual tone and icon for an order timeline step in a conversation. */
export function orderStepMeta(kind: string): { tone: OrderStepTone; icon: OrderStepIcon; tag: string } {
  switch (kind) {
    case 'submitted':
      return { tone: 'info', icon: 'receipt', tag: 'Requested' }
    case 'seller_accepted':
      return { tone: 'good', icon: 'check', tag: 'Accepted' }
    case 'buyer_confirmed':
      return { tone: 'good', icon: 'check', tag: 'Confirmed' }
    case 'preparing':
      return { tone: 'active', icon: 'clock', tag: 'Preparing' }
    case 'ready_for_pickup':
      return { tone: 'active', icon: 'bag', tag: 'Ready' }
    case 'dispatched':
      return { tone: 'active', icon: 'truck', tag: 'On the way' }
    case 'delivered':
      return { tone: 'good', icon: 'truck', tag: 'Delivered' }
    case 'completed':
      return { tone: 'good', icon: 'check', tag: 'Completed' }
    case 'seller_proposed_changes':
      return { tone: 'warn', icon: 'alert', tag: 'Updated' }
    case 'seller_declined':
      return { tone: 'bad', icon: 'close', tag: 'Declined' }
    case 'buyer_rejected_proposal':
      return { tone: 'bad', icon: 'close', tag: 'Declined' }
    case 'buyer_cancelled':
    case 'seller_cancelled':
      return { tone: 'bad', icon: 'close', tag: 'Cancelled' }
    case 'problem_reported':
      return { tone: 'bad', icon: 'alert', tag: 'Issue' }
    case 'expired':
      return { tone: 'bad', icon: 'clock', tag: 'Expired' }
    default:
      return { tone: 'info', icon: 'receipt', tag: 'Update' }
  }
}
