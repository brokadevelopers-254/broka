'use client'

// "Pay with escrow" - the independent escrow services BROKA lists, where a
// buyer decides how to pay: the cart, the product page and the store's
// details (2026-10-08).
//
// BROKA holds no deal money for launch, and a store's buyer is often in
// another town, so the safe way to pay is an escrow service. The box is
// loud on purpose - escrow green, its own border - and it carries the rule
// a fake escrow site depends on breaking: open the service yourself, never
// from a link the store sends.
//
// A SERVICE IS NO LONGER A LINK (2026-12-09). Choosing one opens "Prepare your
// deal" (TransactionPrep.tsx): which side of the deal you are on, and the other
// person's name, phone and email, as THAT service asks for them. Its own site
// opens from that step's "Continue to provider", in a new tab, with no referrer
// and no ranking credit from BROKA (nofollow): it is a pointer, not an
// endorsement, and the notice says so. Zeno's "Open <provider>" link in this
// box goes the same way.
//
// THE LIST IS THE API'S (lib/escrow-providers.ts), passed in by the page,
// which fetches it. It used to be a copy typed into lib/safety.ts. When the
// list could not be loaded, the box shows no providers and says so: a stale
// list of "where to send your money" is worse than none.
//
// THE EXPLAINER (EscrowExplainerVideo.tsx), 2026-12-05: BROKA's 1:15 video on
// how escrow works, above the list - someone who has never used escrow
// should see how it goes before they are asked to pick a service. It is a
// large preview card with a play button in every box, the compact ones (the
// cart, a product page) included: it first sat in those as one small folded
// row, and a row nobody noticed taught nobody anything. The card costs the
// page a picture, not the video - that is fetched when someone presses play.
// It is not part of the list and needs nothing from the API, so it shows when
// the list could not load too. It sits below the heading and above the
// providers, so their warnings, links and notices all still follow it.
//
// ZENO (ZenoGuide.tsx), 2026-12-06: under the video, "Let Zeno guide me, step
// by step" opens Zeno's walkthrough on the page, the one the app's Pay with
// escrow screen opens - this box used to say it was in the app. The full box
// also has "Zeno, guide me" on each service, as the app's cards do. All of them
// are buttons: the box holds no link to a service's own site, only the way into
// the preparation step that has one.
import { OPEN_IT_YOURSELF, ZENO_ESCROW } from '@/lib/safety'
import { siteOf, UNAVAILABLE, type EscrowDirectory } from '@/lib/escrow-providers'
import { payingWith } from '@/lib/zeno-guide'

import { EscrowExplainerVideo } from './EscrowExplainerVideo'
import { Icon } from './Icon'
import styles from './shop.module.css'
import { useProviderPrep } from './TransactionPrep'
import { ZenoGuide } from './ZenoGuide'

/** Where the walkthrough's "See escrow services" goes: this box's own list. */
const SERVICES = '#escrow-title'

/** [text] as a sentence: one full stop at the end, not two when the API's wording already has one. */
const sentence = (text: string) => (text && !/[.!?]$/.test(text) ? `${text}.` : text)

const LEAD =
  'Pay through an independent escrow service, under that service\u2019s own rules. They are not run by BROKA, and each is only as protective as its own terms say.'

export function EscrowBox({
  directory = UNAVAILABLE,
  compact = false,
}: {
  directory?: EscrowDirectory
  compact?: boolean
}) {
  const { providers, disclaimer, notices } = directory
  // One preparation dialog for the whole box: the list below and Zeno's links open it.
  const prep = useProviderPrep(directory)
  return (
    <section className={styles.escrowBox} aria-labelledby="escrow-title" data-testid="escrow-box">
      <h2 id="escrow-title" className={styles.escrowTitle}>
        <Icon name="shield" size={20} /> Pay with escrow
      </h2>
      <p className={styles.escrowLead}>{LEAD}</p>
      <EscrowExplainerVideo className={styles.escrowExplainer} />
      <div className={styles.escrowZeno}>
        <p>{ZENO_ESCROW}</p>
        {/* General entry: no provider preselected. ZenoGuide establishes the
            provider first (chips from this directory, or typed name) instead of
            silently assuming Kenya Escrow or running text-only steps. */}
        <ZenoGuide servicesHref={SERVICES} onOpenProvider={prep.openLink} providers={providers} />
      </div>
      {providers.length > 0 ? (
        <ul className={styles.escrowList}>
          {providers.map((p) => (
            <li key={p.id}>
              <button
                type="button"
                className={styles.escrowProvider}
                onClick={() => prep.open(p)}
                data-testid={`escrow-provider-${p.id}`}
              >
                <strong>{p.name}</strong> <span>{siteOf(p.url)}</span>
                <em>
                  Prepare, then open <Icon name="arrow" size={13} />
                </em>
              </button>
              {!compact && (
                <small>
                  {sentence(p.feeSummary)} {p.summary}
                  {p.notToBeConfusedWith ? ` ${p.notToBeConfusedWith}` : ''}
                </small>
              )}
              {p.warning && <small data-testid="escrow-warning">{p.warning}</small>}
              {!compact && (
                <ZenoGuide
                  variant="inline"
                  label="Zeno, guide me"
                  prompt={payingWith(p.name)}
                  visualProviderId={p.id}
                  providers={providers}
                  servicesHref={SERVICES}
                  onOpenProvider={prep.openLink}
                />
              )}
            </li>
          ))}
        </ul>
      ) : (
        <p className={styles.escrowRule} data-testid="escrow-unavailable">
          <Icon name="info" size={16} /> The list of escrow services could not be loaded just now. Try again in a
          minute. Don&rsquo;t use an escrow link a seller sends you instead.
        </p>
      )}
      {notices.map((n) => (
        <p key={n} className={styles.escrowRule}>
          <Icon name="info" size={16} /> {n}
        </p>
      ))}
      <p className={styles.escrowRule}>
        <Icon name="info" size={16} /> {OPEN_IT_YOURSELF}
      </p>
      <p className={styles.escrowDisclaimer}>{disclaimer}</p>
      {prep.modal}
    </section>
  )
}
