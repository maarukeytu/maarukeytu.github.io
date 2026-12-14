// Maarukeytu service worker: push notifications and the number on the app icon
// (2026-12-14, the owner's ask). It does not cache anything or touch page loads.
// A push carries {title, body, url, tag, badge}; badge is the person's count of
// new things, kept on the server (push_badge), so the icon is right even while
// the app is closed.
self.addEventListener('install', () => self.skipWaiting());
self.addEventListener('activate', (e) => e.waitUntil(self.clients.claim()));

self.addEventListener('push', (e) => {
  let d = {};
  try { d = e.data ? e.data.json() : {}; } catch (_) { d = { body: e.data ? e.data.text() : '' }; }
  const title = d.title || 'Maarukeytu.app';
  const jobs = [
    self.registration.showNotification(title, {
      body: d.body || '',
      icon: 'icons/icon-192.png',
      badge: 'icons/badge-96.png',
      tag: d.tag || undefined,
      renotify: !!d.tag,
      data: { url: d.url || './' },
    }),
  ];
  if (typeof d.badge === 'number' && self.navigator && 'setAppBadge' in self.navigator) {
    jobs.push((d.badge > 0 ? self.navigator.setAppBadge(d.badge) : self.navigator.clearAppBadge()).catch(() => {}));
  }
  // an open app refreshes its lists straight away
  jobs.push(self.clients.matchAll({ type: 'window', includeUncontrolled: true })
    .then((cs) => cs.forEach((c) => c.postMessage({ type: 'push', url: d.url || '' }))));
  e.waitUntil(Promise.all(jobs));
});

self.addEventListener('notificationclick', (e) => {
  e.notification.close();
  const url = new URL((e.notification.data && e.notification.data.url) || './', self.registration.scope).href;
  e.waitUntil((async () => {
    const cs = await self.clients.matchAll({ type: 'window', includeUncontrolled: true });
    const c = cs.find((x) => x.url.startsWith(self.registration.scope));
    if (c) {
      c.postMessage({ type: 'open', url });
      try { await c.focus(); } catch (_) {}
      return;
    }
    await self.clients.openWindow(url);
  })());
});
