// A reminder text's conversation link: https://broka.co.ke/store/account/chat/<code>
// ("account" is a reserved store link name). Opens the signed-in account's
// own side of the conversation - the store's page for the buyer, the
// workspace for the store - and nothing for anyone else (LinkResolver.tsx).
import type { Metadata } from 'next'

import { AccountHeader } from '@/components/AccountHeader'
import { LinkResolver } from '@/components/LinkResolver'
import { SiteFooter } from '@/components/SiteFooter'
import account from '@/components/account.module.css'

export const metadata: Metadata = {
  title: 'Your conversation',
  robots: { index: false, follow: false },
}

export const dynamic = 'force-dynamic'

type Props = { params: Promise<{ code: string }> }

export default async function ChatLinkPage({ params }: Props) {
  const { code } = await params
  return (
    <>
      <AccountHeader active="messages" />
      <main id="main-content" className={`page ${account.accountPage}`}>
        <LinkResolver kind="chat" value={code.slice(0, 16)} />
      </main>
      <SiteFooter />
    </>
  )
}
