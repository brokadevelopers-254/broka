// The storefront's service worker (lib/service-worker.ts), at /store/sw.js so
// its scope can be /store/ - every page broka.co.ke passes to this site.
// Never cached for long: a browser checks for a new worker on each
// navigation, and an old one must not linger.
import { SERVICE_WORKER_SCOPE, SERVICE_WORKER_SOURCE } from '@/lib/service-worker'

export const dynamic = 'force-static'

export function GET() {
  return new Response(SERVICE_WORKER_SOURCE, {
    headers: {
      'Content-Type': 'application/javascript; charset=utf-8',
      'Cache-Control': 'no-cache, max-age=0',
      'Service-Worker-Allowed': SERVICE_WORKER_SCOPE,
    },
  })
}
