// A text's order link: https://broka.co.ke/store/order/BK-7K3F9QX2. "order" is
// a reserved store link name (backend stores/naming.py), so no store can
// own this address. The page opens the signed-in account's own page for the
// order - the buyer's or the store's - and nothing for anyone else
// (LinkResolver.tsx). Personal: never indexed, never cached.
import type { Metadata } from 'next'

import { AccountHeader } from '@/components/AccountHeader'
import { LinkResolver } from '@/components/LinkResolver'
import { SiteFooter } from '@/components/SiteFooter'
import account from '@/components/account.module.css'

export const metadata: Metadata = {
  title: 'Your order',
  robots: { index: false, follow: false },
}

export const dynamic = 'force-dynamic'

type Props = { params: Promise<{ reference: string }> }

export default async function OrderLinkPage({ params }: Props) {
  const { reference } = await params
  return (
    <>
      <AccountHeader active="order" />
      <main id="main-content" className={`page ${account.accountPage}`}>
        <LinkResolver kind="order" value={reference.slice(0, 16)} />
      </main>
      <SiteFooter />
    </>
  )
}
