// The escrow providers BROKA lists (GET), as the page reads them
// (lib/escrow-providers.ts directoryView): for a page that has no list of its
// own and needs one at the moment a visitor follows one of Zeno's "Open
// <provider>" links - the store's home page, the store's own order page - so
// the preparation step can check the link against the real list before it
// opens anything (components/TransactionPrep.tsx).
//
// Public, like the list itself: no session is sent, and nothing in the
// answer belongs to a visitor. It is not cached: a provider an administrator
// has just suspended must stop opening from a link in the same minute, and
// when the API cannot answer, this does not either (the page then opens
// nothing rather than trust an old list).
import type { NextRequest } from 'next/server'

import { directoryView, type DirectoryResponse } from '@/lib/escrow-providers'
import { callApi, respond } from '@/lib/session'

export const dynamic = 'force-dynamic'

export async function GET(req: NextRequest) {
  const result = await callApi(req, '/escrow-providers', { auth: false })
  return respond(result, (data) => directoryView((data ?? null) as DirectoryResponse | null))
}
