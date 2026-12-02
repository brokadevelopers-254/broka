// The web app manifest: what BROKA is when it is added to a Home Screen. On
// an iPhone or iPad that is the only way a website can show notifications
// (iOS 16.4 and later), so it opens standalone, on the account's updates.
// At /store/manifest.webmanifest: broka.co.ke passes only /store/* and
// /store-assets/* to this site (lib/links.ts).
import { webAppManifest } from '@/lib/web-app'

export const dynamic = 'force-static'

export function GET() {
  return new Response(JSON.stringify(webAppManifest()), {
    headers: {
      'Content-Type': 'application/manifest+json; charset=utf-8',
      'Cache-Control': 'public, max-age=3600',
    },
  })
}
