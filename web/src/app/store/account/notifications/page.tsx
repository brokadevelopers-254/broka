// The account's updates and notification settings:
// https://broka.co.ke/store/account/notifications ("account" is a reserved
// store link name). Read in the browser with the person's own session
// (NotificationCenter): personal, so never indexed and never cached. It is
// also where BROKA opens from the Home Screen (the web app manifest).
import type { Metadata } from 'next'

import { AccountHeader } from '@/components/AccountHeader'
import { NotificationCenter } from '@/components/NotificationCenter'
import { SiteFooter } from '@/components/SiteFooter'
import account from '@/components/account.module.css'

export const metadata: Metadata = {
  title: 'Your updates',
  robots: { index: false, follow: false },
}

export const dynamic = 'force-dynamic'

export default function NotificationsPage() {
  return (
    <>
      <AccountHeader active="notifications" />
      <main id="main-content" className={`page ${account.accountPage}`}>
        <NotificationCenter />
      </main>
      <SiteFooter />
    </>
  )
}
