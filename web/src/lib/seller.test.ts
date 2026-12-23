// @vitest-environment node
import { existsSync } from 'node:fs'
import { fileURLToPath } from 'node:url'

import { describe, expect, it } from 'vitest'

import { GET as manifestRoute } from '@/app/store/manifest.webmanifest/route'
import { GET as serviceWorkerRoute } from '@/app/store/sw.js/route'

import { SERVICE_WORKER_SOURCE } from './service-worker'
import { parseShillings, shillingsText, threadKey } from './seller'
import { MANIFEST_PATH, webAppManifest } from './web-app'

describe('amounts a store types', () => {
  it('reads shillings as the API takes them, in cents', () => {
    expect(parseShillings('250')).toBe(25_000)
    expect(parseShillings(' 1,200 ')).toBe(120_000)
    expect(parseShillings('99.5')).toBe(9_950)
    expect(parseShillings('KES 15,000.75')).toBe(1_500_075)
  })

  it("refuses what isn't an amount, rather than guess one", () => {
    for (const text of ['', 'two hundred', '-5', '1.234', '1e3', '12.3.4', '9999999999']) expect(parseShillings(text)).toBeNull()
  })

  it('writes cents back as a person would type them', () => {
    expect(shillingsText(25_000)).toBe('250')
    expect(shillingsText(9_950)).toBe('99.50')
    expect(shillingsText(null)).toBe('')
  })

  it("names a conversation as the API does", () => {
    expect(threadKey({ listing_id: null, store_id: 's1', buyer_id: 'b1' })).toBe('store:s1:b1')
    expect(threadKey({ listing_id: 'l1', store_id: 's1', buyer_id: 'b1' })).toBe('listing:l1:b1')
  })
})

describe('BROKA on a Home Screen', () => {
  const asset = (path: string) => fileURLToPath(new URL(`../../public${path}`, import.meta.url))

  it("opens standalone on the account's updates, inside the store pages' scope", () => {
    const m = webAppManifest()
    expect(m.display).toBe('standalone')
    expect(m.start_url.startsWith(m.scope)).toBe(true)
    expect(m.scope).toBe('/store/')
  })

  it('every icon it names, and the notification badge, is a file this site serves', () => {
    const icons = webAppManifest().icons.map((i) => i.src)
    expect(icons).toContain('/store-assets/icon-maskable-512.png')
    const badge = /var BADGE = '([^']+)'/.exec(SERVICE_WORKER_SOURCE)![1]!
    const icon = /var ICON = '([^']+)'/.exec(SERVICE_WORKER_SOURCE)![1]!
    for (const src of [...icons, badge, icon]) expect(existsSync(asset(src)), src).toBe(true)
  })

  it('is served at the address the pages link to, as a manifest', async () => {
    expect(MANIFEST_PATH).toBe('/store/manifest.webmanifest')
    const res = manifestRoute()
    expect(res.headers.get('content-type')).toContain('application/manifest+json')
    expect(res.headers.get('cache-control')).toBe('public, max-age=3600')
    expect(await res.json()).toEqual(webAppManifest())
  })

  it('serves the service worker with the scope header and no long cache', async () => {
    const res = serviceWorkerRoute()
    expect(res.headers.get('content-type')).toContain('application/javascript')
    expect(res.headers.get('service-worker-allowed')).toBe('/store/')
    expect(res.headers.get('cache-control')).toBe('no-cache, max-age=0')
  })
})
