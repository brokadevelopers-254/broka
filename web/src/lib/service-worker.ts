// The storefront's service worker, served at /store/sw.js
// (app/store/sw.js/route.ts) with the scope /store/. Plain JavaScript, kept
// here as text so the route serves exactly what the tests run
// (service-worker.test.ts evaluates this same string).
//
// It does three things and nothing else - no caching, no offline pages, no
// fetch handling, so it can never serve a stale page or a stale order:
//
//   push              shows the notification BROKA sent, after asking this
//                     site who is signed in on this browser now. A
//                     notification for anyone else (the browser changed hands,
//                     or nobody is signed in) is shown only as "you have an
//                     update - sign in to see it", and the browser is
//                     unbound from the other account (/api/stores/push/sync).
//                     A failed check shows the notification: it carries
//                     nothing private by construction (no message text,
//                     address, amount or payment detail).
//   notificationclick opens the order or conversation the notification is
//                     about - a path on this site under /store/, nothing else.
//   receipts          tells BROKA it showed the notification, or that it was
//                     tapped, with the token the notification itself carried:
//                     the only "delivered" and "opened" there are.
//
// pushsubscriptionchange re-subscribes when the browser's push service
// rotates the subscription, and tells BROKA which one it replaces.

export const SERVICE_WORKER_PATH = '/store/sw.js'
export const SERVICE_WORKER_SCOPE = '/store/'

export const SERVICE_WORKER_SOURCE = String.raw`/* BROKA - store order and message notifications. Scope: /store/ */
'use strict';

var SESSION_URL = '/api/stores/session';
var SYNC_URL = '/api/stores/push/sync';
var RECEIPT_URL = '/api/stores/push/receipt';
var SUBSCRIBE_URL = '/api/stores/push/subscription';
var HOME = '/store/account/notifications';
var ICON = '/store-assets/icon.png';
var BADGE = '/store-assets/badge-72.png';
var GENERIC_TITLE = 'BROKA';
var GENERIC_BODY = 'You have a new update on BROKA. Sign in to see it.';

self.addEventListener('install', function () { self.skipWaiting(); });
self.addEventListener('activate', function (event) { event.waitUntil(self.clients.claim()); });

function safePath(url) {
  if (typeof url !== 'string' || !url) return HOME;
  try {
    var u = new URL(url, self.location.origin);
    if (u.origin !== self.location.origin || u.pathname.indexOf('/store/') !== 0) return HOME;
    return u.pathname + u.search;
  } catch (e) {
    return HOME;
  }
}

function hex(buffer) {
  return Array.prototype.map.call(new Uint8Array(buffer), function (b) {
    return ('0' + b.toString(16)).slice(-2);
  }).join('');
}

function recipientTag(userId) {
  return crypto.subtle.digest('SHA-256', new TextEncoder().encode('broka-recipient:' + userId))
    .then(function (digest) { return hex(digest).slice(0, 24); });
}

// Who is signed in on this browser: {signedIn, tag}, or null when it could
// not be told (offline, the site slow to answer).
function whoIsSignedIn() {
  var controller = typeof AbortController === 'function' ? new AbortController() : null;
  var timer = controller ? setTimeout(function () { controller.abort(); }, 4000) : null;
  return fetch(SESSION_URL, { credentials: 'same-origin', cache: 'no-store', signal: controller ? controller.signal : undefined })
    .then(function (res) {
      if (timer) clearTimeout(timer);
      if (!res.ok) return null;
      return res.json().then(function (data) {
        if (!data || data.signed_in !== true || !data.user || typeof data.user.id !== 'string') {
          return { signedIn: false, tag: null };
        }
        return recipientTag(data.user.id).then(function (tag) { return { signedIn: true, tag: tag }; });
      });
    })
    .catch(function () { return null; });
}

function post(url, body) {
  return fetch(url, {
    method: 'POST',
    credentials: 'same-origin',
    headers: { 'Content-Type': 'application/json', 'X-Broka-Web': '1' },
    body: JSON.stringify(body)
  }).catch(function () { return undefined; });
}

function showGeneric() {
  return self.registration.showNotification(GENERIC_TITLE, {
    body: GENERIC_BODY, tag: 'broka-update', icon: ICON, badge: BADGE, data: { url: HOME }
  });
}

function onPush(event) {
  var data = null;
  try { data = event.data ? event.data.json() : null; } catch (e) { data = null; }
  if (!data || data.v !== 1) return showGeneric();
  return whoIsSignedIn().then(function (who) {
    var someoneElse = who !== null && (!who.signedIn || who.tag !== data.r);
    if (someoneElse) {
      var unbind = who.signedIn
        ? self.registration.pushManager.getSubscription().then(function (sub) {
            return sub ? post(SYNC_URL, { endpoint: sub.endpoint }) : undefined;
          }).catch(function () { return undefined; })
        : Promise.resolve();
      return Promise.all([showGeneric(), unbind]).then(function () {
        return data.d && data.t ? post(RECEIPT_URL, { d: data.d, t: data.t, e: 'shown_generic' }) : undefined;
      });
    }
    var tag = typeof data.tag === 'string' && data.tag ? data.tag : undefined;
    return self.registration.showNotification(String(data.title || 'BROKA').slice(0, 120), {
      body: String(data.body || '').slice(0, 240),
      tag: tag,
      renotify: Boolean(data.renotify && tag),
      icon: ICON,
      badge: BADGE,
      timestamp: typeof data.ts === 'number' ? data.ts : Date.now(),
      data: { url: safePath(data.url), d: data.d, t: data.t }
    }).then(function () {
      return data.d && data.t ? post(RECEIPT_URL, { d: data.d, t: data.t, e: 'shown' }) : undefined;
    });
  });
}

self.addEventListener('push', function (event) { event.waitUntil(onPush(event)); });

function onClick(event) {
  event.notification.close();
  var info = event.notification.data || {};
  var target = new URL(safePath(info.url), self.location.origin).href;
  return self.clients.matchAll({ type: 'window', includeUncontrolled: true }).then(function (windows) {
    for (var i = 0; i < windows.length; i++) {
      if (windows[i].url === target && typeof windows[i].focus === 'function') return windows[i].focus();
    }
    return self.clients.openWindow ? self.clients.openWindow(target) : undefined;
  }).then(function () {
    return info.d && info.t ? post(RECEIPT_URL, { d: info.d, t: info.t, e: 'clicked' }) : undefined;
  });
}

self.addEventListener('notificationclick', function (event) { event.waitUntil(onClick(event)); });

self.addEventListener('pushsubscriptionchange', function (event) {
  var old = event.oldSubscription;
  var key = old && old.options ? old.options.applicationServerKey : null;
  if (!key) return;
  event.waitUntil(Promise.resolve(event.newSubscription || self.registration.pushManager.subscribe({
    userVisibleOnly: true, applicationServerKey: key
  })).then(function (fresh) {
    var json = fresh.toJSON();
    return post(SUBSCRIBE_URL, { endpoint: json.endpoint, keys: json.keys, previous_endpoint: old.endpoint, restore: true });
  }).catch(function () { return undefined; }));
});
`
