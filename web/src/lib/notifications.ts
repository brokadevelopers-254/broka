// How the website tells someone about their orders and conversations, as the
// API describes it (backend api/domains/notifications/router.py): the
// account's choices, the badge counts, the order updates feed, and what
// happened on each channel.
//
// Texts and browser notifications only ever say that something happened and
// where to look - never what a message says, an address or anything about a
// payment. "Accepted" by the SMS provider or the push service is not
// "delivered": that is only ever said from the provider's delivery report or
// the browser's own receipt.

export type PreferenceName = 'order_sms' | 'message_reminder_sms' | 'browser_push' | 'marketing_sms'

export interface Preference {
  enabled: boolean
  /** The person's own choice (false: the default applies). */
  chosen: boolean
  category: 'transactional' | 'marketing'
}

export interface BrowserSubscription {
  id: string
  label: string
  created_at: string | null
  last_notified_at: string | null
  /** Turned on in the session this page is signed in with. */
  this_session: boolean
}

export interface NotificationSettings {
  preferences: Record<PreferenceName, Preference>
  /** The account's number, masked: "+254 7•• ••• 678". */
  phone: string | null
  phone_verified: boolean
  quiet_hours: { start: string; end: string; timezone: string }
  browsers: BrowserSubscription[]
  web_push: { available: boolean }
}

export interface NotificationSummary {
  order_updates_unread: number
  conversations_unread: number
  seller: {
    store: { id: string; name: string; slug: string }
    orders_new: number
    orders_needs_action: number
    conversations_awaiting_reply: number
    conversations_unread: number
  } | null
}

export interface OrderUpdate {
  id: string
  order_id: string
  kind: string
  role: 'buyer' | 'seller'
  title: string
  body: string
  created_at: string | null
  read: boolean
}

export interface UpdatesFeed {
  items: OrderUpdate[]
  unread: number
}

/** The account's own notification pages: one address under BROKA's
 *  reserved "account" name (backend stores/naming.py), so no store owns it. */
export const notificationsPath = '/store/account/notifications'

/** What each preference is called and what it covers, in the words the
 *  settings page uses. Transactional ones are about the person's own orders
 *  and conversations; marketing is a separate consent. */
export const PREFERENCE_COPY: Record<Exclude<PreferenceName, 'browser_push'>, { label: string; detail: string }> = {
  order_sms: {
    label: 'Texts about orders',
    detail:
      'A new order to your store that is still waiting after five minutes, and the important changes to orders you place: accepted, changed, declined, cancelled, ready, on its way, reported delivered.',
  },
  message_reminder_sms: {
    label: 'Texts when a conversation is waiting for you',
    detail:
      'One text when a store - or, for your store, a customer - has waited five minutes for your reply. Never the message itself, and only once until you answer.',
  },
  marketing_sms: {
    label: 'Offers and news from BROKA',
    detail: 'Promotional texts. Off unless you turn them on - signing in, ordering or messaging never turns them on.',
  },
}
