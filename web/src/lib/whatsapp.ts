// Buyer-facing WhatsApp links for a store's opt-in WhatsApp number
// (`store.whatsapp_phone`). The backend normalizes and stores it in E.164
// form (`+254712345678`); wa.me wants the digits only, with no `+`.

export function whatsappDigits(phone: string | null | undefined): string | null {
  const raw = (phone ?? '').trim()
  if (!raw || /[a-z]/i.test(raw)) return null
  const plus = raw.startsWith('+')
  const body = plus ? raw.slice(1) : raw
  const digits = body.replace(/[\s\-().]/g, '')
  if (!/^\d{9,15}$/.test(digits)) return null
  return digits
}

/** A https://wa.me/<digits> link, optionally prefilled with a greeting, or null
 *  when the store set no WhatsApp number (the button then stays hidden). */
export function whatsappUrl(phone: string | null | undefined, message?: string): string | null {
  const digits = whatsappDigits(phone)
  if (!digits) return null
  const text = message?.trim()
  return `https://wa.me/${digits}${text ? `?text=${encodeURIComponent(text)}` : ''}`
}

export function whatsappGreeting(storeName: string, productName?: string | null): string {
  return productName
    ? `Hello ${storeName}, I'm asking about "${productName}" on your BROKA store.`
    : `Hello ${storeName}, I found your store on BROKA and would like to ask a question.`
}
