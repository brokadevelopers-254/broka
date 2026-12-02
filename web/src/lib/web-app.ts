// BROKA as an installed web app (the manifest at /store/manifest.webmanifest).
import { asset } from './links'
import { notificationsPath } from './notifications'

export const MANIFEST_PATH = '/store/manifest.webmanifest'

export function webAppManifest() {
  return {
    // Stable: the app's identity does not change when its start page does.
    id: '/store/',
    name: 'BROKA',
    short_name: 'BROKA',
    description: 'Your orders and conversations with stores on BROKA.',
    start_url: `${notificationsPath}?source=home_screen`,
    scope: '/store/',
    display: 'standalone',
    background_color: '#04050b',
    theme_color: '#04050b',
    icons: [
      { src: asset('/icon.png'), sizes: '192x192', type: 'image/png', purpose: 'any' },
      { src: asset('/icon-512.png'), sizes: '512x512', type: 'image/png', purpose: 'any' },
      { src: asset('/icon-maskable-512.png'), sizes: '512x512', type: 'image/png', purpose: 'maskable' },
    ],
  }
}
