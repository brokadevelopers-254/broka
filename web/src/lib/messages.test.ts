import { describe, expect, it } from 'vitest'

import {
  dayLabel,
  daysOf,
  groupTimelineEntries,
  listTime,
  mention,
  type OrderStep,
  sendFailure,
  type ThreadMessage,
  timelineOf,
  timeLabel,
  orderStepMeta,
} from './messages'

// 10:00 on Wednesday 18 November 2026 in Nairobi (UTC+3).
const NOW = new Date('2026-11-18T07:00:00Z')

const msg = (id: string, role: 'buyer' | 'seller', at: string, over: Partial<ThreadMessage> = {}): ThreadMessage => ({
  id,
  role,
  content: `message ${id}`,
  kind: 'text',
  created_at: at,
  ...over,
})

describe('times in a conversation', () => {
  it('are Kenya time on a 24-hour clock, whatever the visitor\'s clock says', () => {
    expect(timeLabel('2026-11-18T05:04:00Z')).toBe('08:04')
    expect(timeLabel('2026-11-17T21:30:00Z')).toBe('00:30')
    expect(timeLabel(null)).toBe('')
    expect(timeLabel('not a date')).toBe('')
  })

  it('names the day as people say it: today, yesterday, then the date', () => {
    expect(dayLabel('2026-11-18T05:00:00Z', NOW)).toBe('Today')
    // 22:00 UTC on the 17th is already the 18th in Nairobi.
    expect(dayLabel('2026-11-17T22:00:00Z', NOW)).toBe('Today')
    expect(dayLabel('2026-11-17T20:00:00Z', NOW)).toBe('Yesterday')
    expect(dayLabel('2026-11-12T09:00:00Z', NOW)).toBe('Thu 12 Nov')
    expect(dayLabel('2025-12-24T09:00:00Z', NOW)).toBe('24 Dec 2025')
  })

  it('a list of conversations shows the time today, the weekday this week, the date before that', () => {
    expect(listTime('2026-11-18T05:04:00Z', NOW)).toBe('08:04')
    expect(listTime('2026-11-17T09:00:00Z', NOW)).toBe('Yesterday')
    expect(listTime('2026-11-14T09:00:00Z', NOW)).toBe('Sat')
    expect(listTime('2026-11-02T09:00:00Z', NOW)).toBe('2 Nov')
    expect(listTime('2025-11-02T09:00:00Z', NOW)).toBe('2 Nov 2025')
    expect(listTime(null, NOW)).toBe('')
  })
})

describe('a conversation in days and turns', () => {
  it('draws consecutive messages from one side, minutes apart, as one turn under the last one\'s time', () => {
    const days = daysOf(
      [
        msg('a', 'buyer', '2026-11-18T05:00:00Z'),
        msg('b', 'buyer', '2026-11-18T05:02:00Z'),
        msg('c', 'seller', '2026-11-18T05:03:00Z'),
        msg('d', 'seller', '2026-11-18T05:30:00Z'),
      ],
      NOW,
    )
    expect(days).toHaveLength(1)
    expect(days[0]!.label).toBe('Today')
    expect(days[0]!.turns.map((t) => [t.role, t.messages.map((m) => m.id), t.at])).toEqual([
      ['buyer', ['a', 'b'], '2026-11-18T05:02:00Z'],
      ['seller', ['c'], '2026-11-18T05:03:00Z'],
      // Half an hour later: a new turn, with its own time.
      ['seller', ['d'], '2026-11-18T05:30:00Z'],
    ])
  })

  it('starts a new day at midnight in Kenya, even within a turn', () => {
    const days = daysOf(
      [msg('a', 'buyer', '2026-11-17T20:58:00Z'), msg('b', 'buyer', '2026-11-17T21:01:00Z')],
      NOW,
    )
    expect(days.map((d) => [d.label, d.turns.flatMap((t) => t.messages.map((m) => m.id))])).toEqual([
      ['Yesterday', ['a']],
      ['Today', ['b']],
    ])
  })

  it('keeps every message in order, with a key for each turn, and nothing for an empty thread', () => {
    expect(daysOf([], NOW)).toEqual([])
    const days = daysOf([msg('a', 'buyer', '2026-11-18T05:00:00Z'), msg('b', 'seller', '2026-11-18T05:01:00Z')], NOW)
    const keys = days.flatMap((d) => d.turns.map((t) => t.key))
    expect(new Set(keys).size).toBe(keys.length)
  })
})

describe("the buyer's orders inside the conversation", () => {
  const step = (id: string, at: string, label = 'The store accepted your order'): OrderStep => ({
    id, order_id: 'o1', reference: 'BK-1001', kind: 'seller_accepted', label, created_at: at,
  })

  it('puts each step between the messages where it happened, splitting the turn it falls in', () => {
    const days = timelineOf(
      [
        msg('a', 'buyer', '2026-11-18T05:00:00Z'),
        msg('b', 'buyer', '2026-11-18T05:02:00Z'),
        msg('c', 'seller', '2026-11-18T05:10:00Z'),
      ],
      [step('s1', '2026-11-18T05:01:00Z', 'You sent an order request'), step('s2', '2026-11-18T05:20:00Z')],
      NOW,
    )
    expect(days).toHaveLength(1)
    expect(days[0]!.entries.map((e) => (e.type === 'step' ? `step:${e.step.id}` : `turn:${e.turn.messages.map((m) => m.id)}`)))
      .toEqual(['turn:a', 'step:s1', 'turn:b', 'turn:c', 'step:s2'])
  })

  it('shows steps on days with no messages, and with no messages at all', () => {
    const days = timelineOf([], [step('s1', '2026-11-17T09:00:00Z'), step('s2', '2026-11-18T05:00:00Z')], NOW)
    expect(days.map((d) => [d.label, d.entries.map((e) => e.key)])).toEqual([
      ['Yesterday', ['step-s1']],
      ['Today', ['step-s2']],
    ])
  })

  it('draws the turns exactly as before when there are no steps', () => {
    const messages = [msg('a', 'buyer', '2026-11-18T05:00:00Z'), msg('b', 'buyer', '2026-11-18T05:02:00Z')]
    const days = timelineOf(messages, [], NOW)
    expect(days[0]!.entries.map((e) => (e.type === 'turn' ? e.turn.messages.map((m) => m.id) : []))).toEqual(
      daysOf(messages, NOW)[0]!.turns.map((t) => t.messages.map((m) => m.id)),
    )
  })

  it('keeps a message still being sent last, after every step', () => {
    const days = timelineOf(
      [msg('a', 'buyer', '2026-11-18T05:00:00Z'), msg('p', 'buyer', '', { created_at: null })],
      [step('s1', '2026-11-18T06:00:00Z')],
      NOW,
    )
    expect(days[0]!.entries.map((e) => e.key.split('-')[0])).toEqual(['2026', 'step', '2026'])
    const last = days[0]!.entries.at(-1)!
    expect(last.type === 'turn' && last.turn.messages[0]!.id).toBe('p')
  })
})

describe('what the website shows for a message it cannot show', () => {
  it('names a photo, a voice note or a file, and shows text as it is', () => {
    expect(mention('text')).toBeNull()
    expect(mention('order_request')).toBeNull()
    expect(mention('image')).toBe('📷 A photo - open the BROKA app to see it.')
    expect(mention('voice')).toBe('🎙️ A voice note or file - open the BROKA app.')
  })
})

describe('a message that could not be sent', () => {
  it('offers to send again when that is safe and may work: no connection, too many at once, a server hiccup', () => {
    for (const [status, error] of [
      [0, { code: 'NETWORK', message: "Couldn't reach BROKA" }],
      [429, { code: 'HTTP_429', message: 'Too many store_enquiry attempts. Limit: 12 per 600s.' }],
      [503, { code: 'API_UNREACHABLE', message: "Couldn't reach BROKA." }],
    ] as const) {
      const failure = sendFailure(status, error)
      expect(failure.retryable).toBe(true)
      expect(failure.message).toMatch(/^Not sent - /)
    }
    // The limiter's own wording is for engineers, not buyers.
    expect(sendFailure(429, { message: 'Too many store_enquiry attempts. Limit: 12 per 600s.' }).message).not.toContain(
      'store_enquiry',
    )
  })

  it("passes on the store's refusal, without a retry that would only be refused again", () => {
    const failure = sendFailure(409, { code: 'STORE_NOT_OPEN', message: "Clanix isn't open right now." })
    expect(failure).toEqual({ message: "Not sent - Clanix isn't open right now.", retryable: false })
    expect(sendFailure(401, { code: 'SIGNED_OUT' }).retryable).toBe(false)
  })
})

describe('orderStepMeta', () => {
  it('maps real order lifecycle events to visual tones and tags', () => {
    expect(orderStepMeta('submitted')).toMatchObject({ tone: 'info', icon: 'receipt', tag: 'Requested' })
    expect(orderStepMeta('seller_accepted')).toMatchObject({ tone: 'good', icon: 'check', tag: 'Accepted' })
    expect(orderStepMeta('buyer_confirmed')).toMatchObject({ tone: 'good', icon: 'check', tag: 'Confirmed' })
    expect(orderStepMeta('preparing')).toMatchObject({ tone: 'active', icon: 'clock', tag: 'Preparing' })
    expect(orderStepMeta('dispatched')).toMatchObject({ tone: 'active', icon: 'truck', tag: 'On the way' })
    expect(orderStepMeta('seller_proposed_changes')).toMatchObject({ tone: 'warn', icon: 'alert', tag: 'Updated' })
    expect(orderStepMeta('seller_cancelled')).toMatchObject({ tone: 'bad', icon: 'close', tag: 'Cancelled' })
    expect(orderStepMeta('unknown_event')).toMatchObject({ tone: 'info', icon: 'receipt', tag: 'Update' })
  })
})

describe('groupTimelineEntries', () => {
  const step = (id: string, orderId: string, minute: number): OrderStep => ({
    id,
    order_id: orderId,
    reference: `BK-${orderId}`,
    kind: 'preparing',
    label: `Update ${id}`,
    created_at: new Date(Date.UTC(2026, 10, 18, 5, minute)).toISOString(),
  })

  it('merges only adjacent steps of the same order - never across a message or another order', () => {
    const m = msg('m1', 'buyer', '2026-11-18T05:10:00Z')
    const groups = groupTimelineEntries([
      { type: 'step', key: 's1', step: step('e1', 'o1', 1) },
      { type: 'step', key: 's2', step: step('e2', 'o1', 2) },
      { type: 'turn', key: 't1', turn: { key: 't1', role: 'buyer', messages: [m], at: m.created_at } },
      { type: 'step', key: 's3', step: step('e3', 'o1', 11) },
      { type: 'step', key: 's4', step: step('e4', 'o2', 12) },
    ])
    expect(groups.map((g) => g.type)).toEqual(['steps', 'turn', 'steps', 'steps'])
    expect(groups[0]!.type === 'steps' && groups[0]!.steps.map((s) => s.id)).toEqual(['e1', 'e2'])
    expect(groups[2]!.type === 'steps' && groups[2]!.steps.map((s) => s.id)).toEqual(['e3'])
    expect(groups[3]!.type === 'steps' && groups[3]!.steps.map((s) => s.id)).toEqual(['e4'])
  })
})
