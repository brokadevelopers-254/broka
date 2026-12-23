'use client'

// Android Chrome's one-tap "Add BROKA to Home Screen" (the
// beforeinstallprompt event). iOS Safari has no such event; NotificationOptIn
// shows its manual Share -> Add to Home Screen steps there instead.
//
// The event is caught at module level, before the opt-in card mounts: Chrome
// fires it once after load. Calling preventDefault() keeps Chrome's own
// mini-infobar out of the way, so the button inside NotificationOptIn is the
// single, deliberate way to install - and only after the buyer has done
// something on the site (writing to a store, opening an order, settings).
import { useCallback, useEffect, useState } from 'react'

import { isStandalone } from './push-client'

export interface BeforeInstallPromptEvent extends Event {
  prompt(): Promise<void>
  userChoice: Promise<{ outcome: 'accepted' | 'dismissed'; platform: string }>
}

type InstallSnapshot = { canInstall: boolean; installed: boolean }
export type InstallOutcome = 'accepted' | 'dismissed' | 'unavailable'

let deferredPrompt: BeforeInstallPromptEvent | null = null
let appInstalled = false
let listening = false
const subscribers = new Set<() => void>()

function snapshot(): InstallSnapshot {
  const installed = appInstalled || isStandalone()
  return { canInstall: !installed && deferredPrompt !== null, installed }
}

function emit() {
  for (const listener of subscribers) listener()
}

function listen() {
  if (listening || typeof window === 'undefined') return
  listening = true
  window.addEventListener('beforeinstallprompt', (event) => {
    // Keep Chrome's own prompt away: BROKA offers install in the opt-in card.
    event.preventDefault()
    deferredPrompt = event as BeforeInstallPromptEvent
    emit()
  })
  window.addEventListener('appinstalled', () => {
    // Installed (or already installed): the button is done everywhere.
    deferredPrompt = null
    appInstalled = true
    emit()
  })
}

// Attach as soon as the client bundle loads, so an event Chrome fires before
// React mounts the card is not lost.
listen()

/** True in a browser tab; false once BROKA runs from the Home Screen. */
export function isInstalledApp(): boolean {
  return appInstalled || isStandalone()
}

/** Tests: forget a captured prompt and installation state. */
export function resetPwaInstall() {
  deferredPrompt = null
  appInstalled = false
  emit()
}

/**
 * The captured install prompt, for a card that offers adding BROKA to the
 * Home Screen. `canInstall` is false once installed (including standalone),
 * after a dismissal, or when the browser has not offered the prompt.
 */
export function usePwaInstall(): InstallSnapshot & { promptInstall: () => Promise<InstallOutcome> } {
  const [state, setState] = useState<InstallSnapshot>(() => snapshot())

  useEffect(() => {
    listen()
    const update = () => setState(snapshot())
    subscribers.add(update)
    update()
    return () => {
      subscribers.delete(update)
    }
  }, [])

  const promptInstall = useCallback(async (): Promise<InstallOutcome> => {
    const event = deferredPrompt
    if (!event) return 'unavailable'
    // One press, one prompt: Chrome's event is single-use, and a dismissal
    // hides the button until the browser offers it again.
    deferredPrompt = null
    emit()
    try {
      await event.prompt()
      const choice = await event.userChoice
      return choice?.outcome === 'accepted' ? 'accepted' : 'dismissed'
    } catch {
      return 'dismissed'
    }
  }, [])

  return { ...state, promptInstall }
}
