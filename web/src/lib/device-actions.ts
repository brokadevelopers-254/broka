// What the browser lets the preparation step do on the person's behalf: copy
// text, offer it to the system share sheet, and - where the browser has one -
// pick ONE contact. Each is called only from a button the person pressed, and
// each one fails into a sentence, never an exception.
//
// Nothing here talks to BROKA's servers or keeps anything: the text goes to the
// clipboard or the share sheet and is forgotten.

/** Puts [text] on the clipboard. False when the browser would not. */
export async function copyText(text: string): Promise<boolean> {
  try {
    if (typeof navigator !== 'undefined' && navigator.clipboard?.writeText) {
      await navigator.clipboard.writeText(text)
      return true
    }
  } catch {
    // Fall through to the older way.
  }
  try {
    if (typeof document === 'undefined') return false
    // The older way, for a browser or page without the clipboard API: select
    // the text in a field that is not shown and copy that.
    const field = document.createElement('textarea')
    field.value = text
    field.setAttribute('readonly', '')
    field.style.position = 'fixed'
    field.style.opacity = '0'
    field.style.pointerEvents = 'none'
    document.body.appendChild(field)
    field.select()
    const copied = typeof document.execCommand === 'function' && document.execCommand('copy')
    field.remove()
    return copied === true
  } catch {
    return false
  }
}

/**
 * Offers [text] to the system share sheet. It never sends anything itself:
 * the person picks the app and the recipient and presses send there.
 *
 *  - "shared": the sheet closed having handed the text to an app,
 *  - "cancelled": the person closed it (not an error),
 *  - "unavailable": this browser has no share sheet (the caller copies the text instead),
 *  - "failed": it exists but would not open.
 */
export type ShareOutcome = 'shared' | 'cancelled' | 'unavailable' | 'failed'

export async function shareText(text: string): Promise<ShareOutcome> {
  if (typeof navigator === 'undefined' || typeof navigator.share !== 'function') return 'unavailable'
  try {
    await navigator.share({ text })
    return 'shared'
  } catch (e) {
    return (e as { name?: string } | null)?.name === 'AbortError' ? 'cancelled' : 'failed'
  }
}

// ── Choosing the other person from contacts ───────────────────────────────

/** What one picked contact hands over. */
export interface PickedContact {
  name: string | null
  phones: string[]
  emails: string[]
}

interface ContactsManager {
  select(
    properties: string[],
    options?: { multiple?: boolean },
  ): Promise<{ name?: string[]; tel?: string[]; email?: string[] }[]>
}

const contactsOf = (): ContactsManager | null => {
  if (typeof navigator === 'undefined' || typeof window === 'undefined') return null
  const manager = (navigator as Navigator & { contacts?: ContactsManager }).contacts
  return manager && typeof manager.select === 'function' && 'ContactsManager' in window ? manager : null
}

/**
 * Whether this browser has the Contact Picker API (Chrome on Android, at the
 * time of writing). Optional everywhere: a page that has none still has
 * typing and "Request details".
 */
export const contactPickerSupported = (): boolean => contactsOf() !== null

export type ContactPickerProblem = 'unavailable' | 'denied' | 'failed'

export class ContactPickerError extends Error {
  constructor(readonly problem: ContactPickerProblem) {
    super(problem)
    this.name = 'ContactPickerError'
  }
}

const strings = (value: unknown, limit: number): string[] =>
  (Array.isArray(value) ? value : [])
    .filter((v): v is string => typeof v === 'string' && v.trim() !== '')
    .map((v) => v.trim().slice(0, 200))
    .slice(0, limit)

/**
 * The browser's own contact picker, for ONE contact: the person browses their
 * contacts in the browser's UI and chooses; the page is handed only the
 * contact chosen, and only the properties asked for - never the address book.
 * Must be called from a press. Null when the picker was closed without a
 * choice, which is not an error.
 */
export async function pickContact(options: { email: boolean }): Promise<PickedContact | null> {
  const manager = contactsOf()
  if (!manager) throw new ContactPickerError('unavailable')
  try {
    const picked = await manager.select(options.email ? ['name', 'tel', 'email'] : ['name', 'tel'], { multiple: false })
    const contact = picked?.[0]
    if (!contact) return null
    return {
      name: strings(contact.name, 1)[0] ?? null,
      phones: strings(contact.tel, 5),
      emails: options.email ? strings(contact.email, 5) : [],
    }
  } catch (e) {
    const name = (e as { name?: string } | null)?.name
    if (name === 'AbortError') return null
    if (name === 'SecurityError' || name === 'NotAllowedError') throw new ContactPickerError('denied')
    throw new ContactPickerError('failed')
  }
}
