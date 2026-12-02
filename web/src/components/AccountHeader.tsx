// The top of the buyer's own BROKA pages - their orders and their messages,
// from every store. Deliberately not a store's header: a list with three
// shops' orders in it must not look like one shop's page. So BROKA is the
// brand here, the account's two sections are the tabs, and the way back to
// shopping names the store the buyer came from (LastStore.tsx).
import Image from 'next/image'

import { asset } from '@/lib/links'

import { type AccountPage, AccountTabs } from './AccountTabs'
import { HomeLink } from './HomeLink'
import { ContinueShopping } from './LastStore'
import styles from './store-nav.module.css'

export type { AccountPage }

/** The top of every account page. The tabs are drawn in the browser
 *  (AccountTabs.tsx): their badges are this account's own counts. */
export function AccountHeader({ active }: { active: AccountPage }) {
  return (
    <>
      <a className="skip-link" href="#main-content">
        Skip to content
      </a>
      <header className={styles.accountHeader}>
        <div className={styles.accountBar}>
          {/* The logo is unoptimized: /_next/image on broka.co.ke is the BROKA website's (SiteHeader.tsx). */}
          <HomeLink className={styles.accountBrand} aria-label="BROKA home">
            <Image src={asset('/logo.png')} unoptimized alt="" width={30} height={30} priority />
            <span className={styles.accountWord}>BROKA</span>
          </HomeLink>
          <span className={styles.accountContext}>Your account</span>
          <ContinueShopping className={styles.continue} />
        </div>
        <AccountTabs active={active} />
      </header>
    </>
  )
}
