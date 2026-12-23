'use client'

import { useEffect, useState } from 'react'

import { Icon } from './Icon'

function haversineKm(lat1: number, lng1: number, lat2: number, lng2: number): number {
  const toRad = (deg: number) => (deg * Math.PI) / 180
  const dLat = toRad(lat2 - lat1)
  const dLng = toRad(lng2 - lng1)
  const a =
    Math.sin(dLat / 2) ** 2 +
    Math.cos(toRad(lat1)) * Math.cos(toRad(lat2)) * Math.sin(dLng / 2) ** 2
  return 6371 * 2 * Math.atan2(Math.sqrt(a), Math.sqrt(1 - a))
}

function formatDistance(km: number, approximate = false): string {
  if (approximate) {
    // Public location is rounded to ~1 km (approx_lat/approx_lng): label it
    // approximate rather than claiming metre-level precision to a pin.
    return `≈ ${km < 10 ? km.toFixed(1) : Math.round(km)} km away`
  }
  if (km < 1) {
    const meters = Math.max(50, Math.round((km * 1000) / 50) * 50)
    return `${meters} m away`
  }
  return km < 10 ? `${km.toFixed(1)} km away` : `${Math.round(km)} km away`
}

export function StoreDistance({
  lat,
  lng,
  approximate = false,
  className,
  buttonClassName,
}: {
  lat: number | null | undefined
  lng: number | null | undefined
  approximate?: boolean
  className?: string
  buttonClassName?: string
}) {
  const [label, setLabel] = useState<string | null>(null)
  const [status, setStatus] = useState<'idle' | 'loading' | 'denied' | 'unavailable'>('idle')

  const hasCoords = typeof lat === 'number' && typeof lng === 'number' && Number.isFinite(lat) && Number.isFinite(lng)

  const locate = () => {
    if (!hasCoords || typeof navigator === 'undefined' || !navigator.geolocation) {
      setStatus('unavailable')
      return
    }
    setStatus('loading')
    navigator.geolocation.getCurrentPosition(
      (pos) => {
        const km = haversineKm(pos.coords.latitude, pos.coords.longitude, lat, lng)
        setLabel(formatDistance(km, approximate))
        setStatus('idle')
      },
      () => {
        setStatus('denied')
      },
      { enableHighAccuracy: false, timeout: 8000, maximumAge: 300000 },
    )
  }

  // If the visitor already granted location permission earlier, compute distance automatically.
  useEffect(() => {
    if (!hasCoords || typeof navigator === 'undefined' || !navigator.permissions?.query) return
    let active = true
    navigator.permissions
      .query({ name: 'geolocation' })
      .then((perm) => {
        if (active && perm.state === 'granted') {
          locate()
        }
      })
      .catch(() => {})
    return () => {
      active = false
    }
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [hasCoords, lat, lng])

  if (!hasCoords) return null

  if (label) {
    return (
      <p className={className} data-testid="store-distance">
        <Icon name="pin" size={14} /> {label}
      </p>
    )
  }

  if (status === 'denied') {
    return (
      <p className={className} data-testid="store-distance-note">
        <Icon name="pin" size={14} /> Enable location access to see distance from you.
      </p>
    )
  }

  if (status === 'unavailable') {
    return (
      <p className={className} data-testid="store-distance-note">
        <Icon name="pin" size={14} /> Location is unavailable on this device.
      </p>
    )
  }

  return (
    <button
      type="button"
      onClick={locate}
      className={buttonClassName}
      disabled={status === 'loading'}
    >
      <Icon name="pin" size={14} />
      <span>{status === 'loading' ? 'Checking distance…' : 'Show distance from you'}</span>
    </button>
  )
}
