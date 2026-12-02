// A store's own page on the website, for its owner:
// https://broka.co.ke/store/seller - its new orders, the orders waiting on
// it and the customers waiting for a reply, without the app. "seller" is a
// reserved store link name (backend stores/naming.py), so no store can own
// this address. Read in the browser with the owner's own session
// (SellerHome): personal, so never indexed and never cached.
import type { Metadata } from 'next'

import { AccountHeader } from '@/components/AccountHeader'
import { SellerHome } from '@/components/SellerHome'
import { SiteFooter } from '@/components/SiteFooter'
import account from '@/components/account.module.css'

export const metadata: Metadata = {
  title: 'Your store',
  robots: { index: false, follow: false },
}

export const dynamic = 'force-dynamic'

export default function SellerPage() {
  return (
    <>
      <AccountHeader active="seller" />
      <main id="main-content" className={`page ${account.accountPage}`}>
        <SellerHome />
      </main>
      <SiteFooter />
    </>
  )
}
