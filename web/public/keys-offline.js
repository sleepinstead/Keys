// Cache only the standalone recovery screen and its public assets.
const CACHE = 'keys-offline-v1';
const OFFLINE_PAGE = '/offline.html';
const ASSETS = [OFFLINE_PAGE, '/connection.css', '/logos/favicon.png', '/logos/mark-tilted.png'];

self.addEventListener('install', (event) => {
  event.waitUntil((async () => {
    const cache = await caches.open(CACHE);
    await cache.addAll(ASSETS);
    await self.skipWaiting();
  })());
});

self.addEventListener('activate', (event) => {
  event.waitUntil((async () => {
    const names = await caches.keys();
    await Promise.all(names.filter((name) => name.startsWith('keys-offline-') && name !== CACHE).map((name) => caches.delete(name)));
    await self.clients.claim();
  })());
});

self.addEventListener('fetch', (event) => {
  const { request } = event;
  const { origin, pathname } = new URL(request.url);
  if (origin !== self.location.origin || request.method !== 'GET') return;

  if (request.mode === 'navigate' && !pathname.startsWith('/api/') && pathname !== '/api') {
    event.respondWith(fetch(request).catch(async () => {
      const cache = await caches.open(CACHE);
      return (await cache.match(OFFLINE_PAGE)) ?? Response.error();
    }));
  } else if (ASSETS.includes(pathname)) {
    event.respondWith(fetch(request).catch(async () => {
      const cache = await caches.open(CACHE);
      return (await cache.match(pathname)) ?? Response.error();
    }));
  }
});
