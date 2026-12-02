// One of a store's orders, as its owner answers it:
// https://broka.co.ke/store/seller/orders/<id> - where a new-order text and
// a browser notification take the store. The page is a frame: the order is
// read in the browser with the owner's session, and the API answers 404 to
// anyone who is not the store's owner (SellerOrderView.tsx).
import type { Metadata } from 'next'

import { AccountHeader } from '@/components/AccountHeader'
import { SellerOrderView } from '@/components/SellerOrderView'
import { SiteFooter } from '@/components/SiteFooter'
import account from '@/components/account.module.css'

export const metadata: Metadata = {
  title: 'Order for your store',
  robots: { index: false, follow: false },
}

export const dynamic = 'force-dynamic'

type Props = { params: Promise<{ orderId: string }> }

export default async function SellerOrderPage({ params }: Props) {
  const { orderId } = await params
  return (
    <>
      <AccountHeader active="seller" />
      <main id="main-content" className={`page ${account.accountPage}`}>
        <SellerOrderView orderId={orderId.slice(0, 64)} />
      </main>
      <SiteFooter />
    </>
  )
}
