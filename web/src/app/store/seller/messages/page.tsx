// A store's conversations with its customers, answered on the website:
// https://broka.co.ke/store/seller/messages, and one conversation with
// ?store=<id>&buyer=<id>&product=<id> - the address a reminder text and a
// browser notification open for the store. Read in the browser with the
// owner's session; the API answers only the store's owner
// (SellerMessages.tsx). Personal: never indexed, never cached.
import type { Metadata } from 'next'

import { AccountHeader } from '@/components/AccountHeader'
import { SellerMessages } from '@/components/SellerMessages'
import { SiteFooter } from '@/components/SiteFooter'
import account from '@/components/account.module.css'

export const metadata: Metadata = {
  title: 'Your customers',
  robots: { index: false, follow: false },
}

export const dynamic = 'force-dynamic'

type Props = { searchParams: Promise<Record<string, string | string[] | undefined>> }

const ID = /^[A-Za-z0-9-]{1,64}$/

/** An id from the address, or nothing: never a value passed on unchecked. */
function id(value: string | string[] | undefined): string | undefined {
  const v = Array.isArray(value) ? value[0] : value
  return v && ID.test(v) ? v : undefined
}

export default async function SellerMessagesPage({ searchParams }: Props) {
  const q = await searchParams
  const store = id(q.store)
  const buyer = store ? id(q.buyer) : undefined
  const product = buyer ? id(q.product) : undefined
  const order = buyer ? id(q.order) : undefined
  return (
    <>
      <AccountHeader active="seller" />
      <main id="main-content" className={`page ${account.accountPage}`}>
        <SellerMessages store={store} buyer={buyer} product={product} order={order} />
      </main>
      <SiteFooter />
    </>
  )
}
