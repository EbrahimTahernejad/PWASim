// Test service worker: shows how a PWA receives PWASim's classic push messages.
self.addEventListener('install', () => self.skipWaiting());
self.addEventListener('activate', (e) => e.waitUntil(self.clients.claim()));
self.addEventListener('push', (e) => {
  const text = e.data ? e.data.text() : '';
  e.waitUntil(self.registration.showNotification('PWASim Test', { body: text }));
});
// PWASim can't fire a real `push` event on macOS WebKit; it posts this message instead.
self.addEventListener('message', (e) => {
  if (e.data && e.data.type === 'pwasim-push') {
    self.clients.matchAll().then((cs) => cs.forEach((c) => c.postMessage({ type: 'pwasim-push-seen', data: e.data.data })));
  }
});
