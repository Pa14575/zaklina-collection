// Mama G's Fabrics service worker: clears old caches and always loads fresh pages and data.
self.addEventListener("install", () => self.skipWaiting());
self.addEventListener("activate", e => e.waitUntil(
  caches.keys()
    .then(keys => Promise.all(keys.map(k => caches.delete(k))))
    .then(() => self.clients.claim())
));
// Pass every request straight to the network (keeps pages and data fresh).
self.addEventListener("fetch", e => {
  if (e.request.method === "GET") e.respondWith(fetch(e.request));
});
