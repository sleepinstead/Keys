// Retire workers installed by earlier versions at this URL.
self.addEventListener('install', (event) => {
  event.waitUntil(self.skipWaiting());
});

self.addEventListener('activate', (event) => {
  event.waitUntil((async () => {
    try {
      const names = await caches.keys();
      await Promise.all(names.filter((name) => name.startsWith('keys-offline-')).map((name) => caches.delete(name)));
    } finally {
      await self.registration.unregister();
    }
  })());
});
