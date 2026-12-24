// The top of a conversation with a store: who it is with - the store's sign
// and name, a link to its shop, and how quickly it usually replies - and,
// for a question about one product, that product, its price and the way
// back to it. On a phone it is the chat screen's header: the way back first,
// then the store, then every other conversation. Deal tools sit on one slim
// bar under it: the Escrow guide and, only when the seller opted in, a direct
// WhatsApp button.
import Link from 'next/link'

import { accountMessagesPath, storeDetailsPath } from '@/lib/links'
import { replyTimeLabel } from '@/lib/ratings'
import { whatsappGreeting, whatsappUrl } from '@/lib/whatsapp'

import { Icon } from './Icon'
import styles from './messaging.module.css'
import { StoreAvatar } from './StoreAvatar'
import { ZenoGuide } from './ZenoGuide'

export interface ChatStore {
  id: string
  slug: string
  name: string
  logo: string | null
  /** The store's home on the website. */
  href: string
  /** Its catalogue: where "Continue shopping" goes. */
  shopHref: string
  /** Seller's opt-in WhatsApp number (E.164). Null/absent hides WhatsApp. */
  whatsappPhone?: string | null
}

export interface ChatProduct {
  id: string
  name: string
  image: string | null
  emoji: string
  /** "KES 15,000", or null when the listing gave none. */
  priceLabel: string | null
  href: string
}

export function ConversationHeader({
  store,
  product,
  back,
  responseMinutes = null,
}: {
  store: ChatStore
  product: ChatProduct | null
  back: { href: string; label: string }
  responseMinutes?: number | null
}) {
  const escrowPrompt = product
    ? `Help me pay for ${product.name}${product.priceLabel ? ` (${product.priceLabel})` : ''} from ${store.name} with escrow, step by step.`
    : `Help me pay ${store.name} with escrow, step by step.`
  const replyLabel = replyTimeLabel(responseMinutes)
  const whatsappHref = whatsappUrl(store.whatsappPhone, whatsappGreeting(store.name, product?.name))

  return (
    <div className={styles.chatTop}>
      <header className={styles.chatHead}>
        <Link href={back.href} className={styles.backButton} aria-label={back.label}>
          <Icon name="back" size={19} />
        </Link>
        <Link href={store.href} className={styles.identity}>
          <StoreAvatar name={store.name} logo={store.logo} size={38} />
          <span className={styles.identityText}>
            <strong>{store.name}</strong>
            <small>{replyLabel ?? 'Store on BROKA'}</small>
          </span>
        </Link>
        <div className={styles.headActions}>
          <Link href={store.shopHref} className={styles.headLink} aria-label={`Continue shopping at ${store.name}`}>
            <Icon name="bag" size={17} />
            <span className={styles.headLinkText} aria-hidden="true">
              Continue shopping
            </span>
          </Link>
          <Link href={accountMessagesPath} className={`${styles.headLink} ${styles.phoneOnly}`} aria-label="All conversations">
            <Icon name="chat" size={17} />
          </Link>
        </div>
      </header>
      <div className={styles.chatTools} aria-label="Deal tools">
        <ZenoGuide
          variant="escrow"
          label="Escrow"
          prompt={escrowPrompt}
          servicesHref={`${storeDetailsPath(store.slug)}#safety-title`}
        />
        {whatsappHref && (
          <a
            href={whatsappHref}
            target="_blank"
            rel="noopener noreferrer"
            className={styles.whatsappCta}
            data-testid="chat-whatsapp"
          >
            <Icon name="whatsapp" size={16} />
            <span>WhatsApp</span>
          </a>
        )}
      </div>
      {product && (
        <Link href={product.href} className={styles.productContext} data-testid="chat-product">
          <span className={styles.productThumb} aria-hidden="true">
            {product.image ? (
              // eslint-disable-next-line @next/next/no-img-element
              <img src={product.image} alt="" loading="lazy" decoding="async" />
            ) : (
              product.emoji
            )}
          </span>
          <span className={styles.productText}>
            <small>About this product</small>
            <strong>{product.name}</strong>
            {product.priceLabel && <span>{product.priceLabel}</span>}
          </span>
          <span className={styles.productGo}>
            View <Icon name="chevron" size={15} />
          </span>
        </Link>
      )}
    </div>
  )
}
